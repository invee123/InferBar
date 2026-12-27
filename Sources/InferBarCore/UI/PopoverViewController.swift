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
        let size = contentVC.preferredContentSize
        // Avoid resetting contentSize every tick when unchanged — that can animate/grow.
        if abs(size.width - contentSize.width) > 0.5 || abs(size.height - contentSize.height) > 0.5 {
            contentSize = size
        }
    }
}
