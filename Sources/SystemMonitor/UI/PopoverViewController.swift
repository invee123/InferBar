import AppKit

/// Popover wrapper: owns the content view controller that renders system metrics.
final class PopoverViewController: NSPopover {

    private lazy var contentVC = PopoverContentViewController()

    override init() {
        super.init()
        self.contentSize = NSSize(width: 280, height: 220)
        self.behavior = .transient
        self.contentViewController = contentVC
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    func update(snapshot: [String: Value]) {
        contentVC.update(snapshot: snapshot)
        self.contentSize = contentVC.preferredContentSize
    }
}
