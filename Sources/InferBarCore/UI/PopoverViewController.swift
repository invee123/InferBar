import AppKit

/// Popover wrapper: owns the content view controller that renders system metrics.
final class PopoverViewController: NSPopover {

    private lazy var contentVC = PopoverContentViewController()

    var onQuit: (() -> Void)? {
        get { contentVC.onQuit }
        set { contentVC.onQuit = newValue }
    }

    var onOpenActivityMonitor: (() -> Void)? {
        get { contentVC.onOpenActivityMonitor }
        set { contentVC.onOpenActivityMonitor = newValue }
    }

    var onSetChargeLimit: ((Int) -> Void)? {
        get { contentVC.onSetChargeLimit }
        set { contentVC.onSetChargeLimit = newValue }
    }

    var onSetStaysAwakeWithLidClosed: ((Bool) -> Void)? {
        get { contentVC.onSetStaysAwakeWithLidClosed }
        set { contentVC.onSetStaysAwakeWithLidClosed = newValue }
    }

    override init() {
        super.init()
        self.contentSize = NSSize(width: 400, height: 380)
        self.behavior = .transient
        self.contentViewController = contentVC
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    func update(snapshot: [String: Value], isStale: Bool = false) {
        contentVC.update(snapshot: snapshot, isStale: isStale)
        applyContentSize()
    }

    func updatePower(state: PowerState, status: PowerController.Status) {
        contentVC.updatePower(state: state, status: status)
        applyContentSize()
    }

    private func applyContentSize() {
        let size = contentVC.preferredContentSize
        // Avoid resetting contentSize every tick when unchanged — that can animate/grow.
        if abs(size.width - contentSize.width) > 0.5 || abs(size.height - contentSize.height) > 0.5 {
            contentSize = size
        }
    }
}
