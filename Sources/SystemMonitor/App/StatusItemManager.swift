import AppKit

// MARK: - StatusItemManager

/// Manages the NSStatusBar item and its popover. Samples collectors on a timer
/// and updates the popover when it is open. Status bar shows an icon only (M3).
final class StatusItemManager: NSObject {

    private let statusItem: NSStatusItem
    private let popover: PopoverViewController
    private let updateTimer: DispatchSourceTimer
    private var cachedSnapshot: [String: Value] = [:]
    private var eventMonitor: Any?

    // MARK: Init

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        popover = PopoverViewController()
        updateTimer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))

        super.init()

        if let button = statusItem.button {
            let image = NSImage(
                systemSymbolName: "gauge.with.dots.needle.67percent",
                accessibilityDescription: "SystemMonitor"
            )
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        updateTimer.schedule(deadline: .now(), repeating: .seconds(1))
        updateTimer.setEventHandler { [weak self] in self?.update() }
        updateTimer.resume()
        update()

        // SYSMON_PREVIEW=1 auto-opens the popover once for screenshot validation.
        if ProcessInfo.processInfo.environment["SYSMON_PREVIEW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self else { return }
                // Ensure we paint from the latest cached sample.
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

    // MARK: Update

    private func update() {
        let collectors: [Collector] = [
            CPUCollector(), MemoryCollector(), DiskCollector(), NetworkCollector(),
            BatteryCollector(), ProcessesCollector(), GPUCollector(), SMCCollector(),
            LMStudioCollector(), LlamaCppCollector()
        ]

        for c in collectors { _ = c.sample() }
        Thread.sleep(forTimeInterval: 0.5)

        var snapshot: [String: Value] = ["timestamp": .str(Date().ISO8601Format())]
        for c in collectors {
            if let m = c.sample() { snapshot[c.name] = .obj(m) }
        }

        cachedSnapshot = snapshot

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.popover.isShown {
                self.popover.update(snapshot: snapshot)
            }
        }
    }

    // MARK: - Popover toggle

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover()
            return
        }
        showPopover()
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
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
