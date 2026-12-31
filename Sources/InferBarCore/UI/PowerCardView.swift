import AppKit

/// Charge limit and lid-sleep controls, showing only what this Mac supports.
final class PowerCardView: NSView {

    var onSetChargeLimit: ((Int) -> Void)?
    var onSetStaysAwakeWithLidClosed: ((Bool) -> Void)?

    private let iconView = NSImageView()
    private let deviceLabel = NSTextField(labelWithString: "")
    private let limitLabel = NSTextField(labelWithString: "Charge limit")
    private let limitPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let lidLabel = NSTextField(labelWithString: "Stay awake with lid closed")
    private let lidSwitch = NSSwitch()
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var limitRow = makeRow(limitLabel, limitPopUp)
    private lazy var lidRow = makeRow(lidLabel, lidSwitch)
    private var currentLimit: Int?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.contentTintColor = .secondaryLabelColor

        deviceLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        deviceLabel.textColor = .secondaryLabelColor
        deviceLabel.lineBreakMode = .byTruncatingTail
        deviceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for label in [limitLabel, lidLabel] {
            label.font = .systemFont(ofSize: 12, weight: .medium)
        }

        limitPopUp.controlSize = .small
        limitPopUp.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        limitPopUp.target = self
        limitPopUp.action = #selector(limitChosen)
        limitPopUp.setAccessibilityLabel(limitLabel.stringValue)

        lidSwitch.controlSize = .mini
        lidSwitch.target = self
        lidSwitch.action = #selector(lidToggled)
        lidSwitch.setAccessibilityLabel(lidLabel.stringValue)

        noteLabel.font = .systemFont(ofSize: 10.5)
        noteLabel.isSelectable = false

        let header = NSStackView(views: [iconView, deviceLabel])
        header.spacing = 6

        let stack = NSStackView(views: [header, limitRow, lidRow, noteLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ] + [header, limitRow, lidRow, noteLabel].map {
            $0.widthAnchor.constraint(equalTo: stack.widthAnchor)
        })
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func configure(state: PowerState, status: PowerController.Status) {
        deviceLabel.stringValue = state.deviceName
        iconView.image = NSImage(
            systemSymbolName: state.staysAwakeWithLidClosed == nil ? "desktopcomputer" : "laptopcomputer",
            accessibilityDescription: nil
        )

        var isBusy = false
        if case .busy = status { isBusy = true }

        limitRow.isHidden = state.chargeLimit == nil
        if let limit = state.chargeLimit { fillMenu(with: limit) }
        limitPopUp.isEnabled = !isBusy

        lidRow.isHidden = state.staysAwakeWithLidClosed == nil
        lidSwitch.state = state.staysAwakeWithLidClosed == true ? .on : .off
        lidSwitch.isEnabled = !isBusy

        switch status {
        case .busy(let text):
            setNote(text, color: .secondaryLabelColor)
        case .failed(let text):
            setNote(text, color: .systemRed)
        case .idle where state.staysAwakeWithLidClosed == true:
            setNote("This Mac won't sleep at all until you turn this off.", color: .systemOrange)
        case .idle:
            setNote(nil, color: .secondaryLabelColor)
        }
    }

    private func fillMenu(with limit: PowerState.ChargeLimit) {
        currentLimit = limit.current
        let menu = NSMenu()
        // Another tool may have set a limit that isn't on the list; still show it.
        var options = limit.options
        if let current = limit.current, !options.contains(current) {
            options = (options + [current]).sorted(by: >)
        }
        if limit.current == nil {
            menu.addItem(makeItem("Not set", tag: 0))
        }
        for percent in options {
            menu.addItem(makeItem(percent == 100 ? "100% (no limit)" : "\(percent)%", tag: percent))
        }
        let needingBatt = limit.optionsNeedingBatt.filter { $0 != limit.current }
        if !needingBatt.isEmpty {
            menu.addItem(.sectionHeader(title: "Needs batt"))
            for percent in needingBatt {
                menu.addItem(makeItem("\(percent)%", tag: percent))
            }
        }
        limitPopUp.menu = menu
        limitPopUp.selectItem(withTag: limit.current ?? 0)
    }

    private func makeItem(_ title: String, tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.tag = tag
        return item
    }

    private func setNote(_ text: String?, color: NSColor) {
        noteLabel.stringValue = text ?? ""
        noteLabel.textColor = color
        noteLabel.isHidden = text == nil
    }

    private func makeRow(_ label: NSTextField, _ control: NSView) -> NSStackView {
        let row = NSStackView(views: [label, NSView(), control])
        row.alignment = .centerY
        return row
    }

    @objc private func limitChosen() {
        let percent = limitPopUp.selectedTag()
        guard percent > 0, percent != currentLimit else { return }
        onSetChargeLimit?(percent)
    }

    @objc private func lidToggled() {
        onSetStaysAwakeWithLidClosed?(lidSwitch.state == .on)
    }

    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
        layer?.borderWidth = 1
    }
}
