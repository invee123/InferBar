import AppKit

/// Compact popover: full-width model header + matching icon metric tiles.
/// Battery percent is intentionally omitted (system menu bar already shows it).
final class PopoverContentViewController: NSViewController {

    private var snapshot: [String: Value] = [:]

    private let rootStack = NSStackView()
    private let modelHeader = ModelHeaderView()
    private let gridStack = NSStackView()
    private var tiles: [String: MetricCardView] = [:]

    private let tileOrder = ["cpu", "memory", "gpu", "temp", "battery"]
    private static let popoverWidth: CGFloat = 400
    private static let sidePad: CGFloat = 12

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 220))
        root.wantsLayer = true

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.distribution = .gravityAreas
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        // Hug content vertically so a taller popover frame can't stretch the stack
        // (that feedback loop was growing height every 1s refresh).
        rootStack.setContentHuggingPriority(.required, for: .vertical)
        rootStack.setContentCompressionResistancePriority(.required, for: .vertical)
        root.addSubview(rootStack)

        // Width is fixed; height comes from content (don't pin bottom or views stretch).
        let side = Self.sidePad
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: root.topAnchor, constant: side),
            rootStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: side),
            rootStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -side),
            rootStack.widthAnchor.constraint(equalToConstant: Self.popoverWidth - side * 2)
        ])

        modelHeader.isHidden = true
        modelHeader.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(modelHeader)
        modelHeader.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        gridStack.orientation = .vertical
        gridStack.alignment = .leading
        gridStack.distribution = .gravityAreas
        gridStack.spacing = 8
        gridStack.translatesAutoresizingMaskIntoConstraints = false
        gridStack.setContentHuggingPriority(.required, for: .vertical)
        gridStack.setContentCompressionResistancePriority(.required, for: .vertical)
        rootStack.addArrangedSubview(gridStack)
        gridStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        for pair in stride(from: 0, to: tileOrder.count, by: 2) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 8
            row.alignment = .top
            row.translatesAutoresizingMaskIntoConstraints = false

            row.addArrangedSubview(makeTile(key: tileOrder[pair]))
            if pair + 1 < tileOrder.count {
                row.addArrangedSubview(makeTile(key: tileOrder[pair + 1]))
            }
            gridStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: gridStack.widthAnchor).isActive = true
        }

        self.view = root
        preferredContentSize = NSSize(width: Self.popoverWidth, height: 220)
    }

    func update(snapshot: [String: Value]) {
        self.snapshot = snapshot
        refresh()
    }

    // MARK: - Tiles

    private func makeTile(key: String) -> MetricCardView {
        let tile = MetricCardView()
        tile.configure(symbol: symbolFor(key), title: titleFor(key), value: "—")
        tile.isHidden = true
        tiles[key] = tile
        return tile
    }

    private func titleFor(_ key: String) -> String {
        switch key {
        case "cpu": return "CPU"
        case "memory": return "RAM"
        case "gpu": return "GPU"
        case "temp": return "Temp"
        case "battery": return "Battery"
        default: return key
        }
    }

    private func symbolFor(_ key: String) -> String {
        switch key {
        case "cpu": return "cpu"
        case "memory": return "memorychip"
        case "gpu": return "square.3.layers.3d"
        case "temp": return "thermometer.medium"
        case "battery": return "battery.100"
        default: return "circle"
        }
    }

    private func refresh() {
        if let model = modelDisplay() {
            modelHeader.configure(name: model.primary, status: model.detail, accent: model.accent)
            modelHeader.isHidden = false
        } else {
            modelHeader.isHidden = true
        }

        setTile("cpu", value: cpuText())
        setTile("memory", value: memoryText())
        setTile("gpu", value: gpuText())
        setTile("temp", value: tempText())
        setTile("battery", value: batteryText())

        for case let row as NSStackView in gridStack.arrangedSubviews {
            let cards = row.arrangedSubviews.compactMap { $0 as? MetricCardView }
            row.isHidden = cards.allSatisfy(\.isHidden)
        }

        preferredContentSize = NSSize(width: Self.popoverWidth, height: intrinsicPopoverHeight())
    }

    /// Stable height from visible subview fitting sizes — never from the view frame,
    /// which grows when NSPopover applies preferredContentSize (feedback loop).
    private func intrinsicPopoverHeight() -> CGFloat {
        view.layoutSubtreeIfNeeded()
        var contentH: CGFloat = 0
        var visible = 0
        for sub in rootStack.arrangedSubviews where !sub.isHidden {
            contentH += ceil(sub.fittingSize.height)
            visible += 1
        }
        if visible > 1 {
            contentH += CGFloat(visible - 1) * rootStack.spacing
        }
        return max(120, contentH + Self.sidePad * 2 + 2)
    }

    private func setTile(_ key: String, value: String?) {
        guard let tile = tiles[key] else { return }
        if let value {
            tile.configure(symbol: symbolFor(key), title: titleFor(key), value: value)
            tile.isHidden = false
        } else {
            tile.isHidden = true
        }
    }

    // MARK: - Metric formatters

    private struct ModelDisplay {
        let primary: String
        let detail: String
        let accent: ModelHeaderView.Accent
    }

    private func modelDisplay() -> ModelDisplay? {
        let backends = [metrics(snapshot["llamacpp"]), metrics(snapshot["lmstudio"])].compactMap { $0 }
        guard !backends.isEmpty else { return nil }

        // 1. Prefer any backend actively running inference (llamacpp first).
        if let activeBackend = backends.first(where: { $0["inference_active"]?.bool == true }) {
            let name = resolveModelName(from: activeBackend) ?? "Active"
            let rates = rateDetail(activeBackend, allowEmpty: true)!
            return ModelDisplay(primary: name, detail: "Running · \(rates)", accent: .emphasis)
        }

        // 2. Next, any backend currently starting/loading a model.
        if let loadingBackend = backends.first(where: { !(valueArr($0["loading_models"]) ?? []).isEmpty }),
           let loadingID = valueArr(loadingBackend["loading_models"])?.first?.string {
            let name = loadingBackend["display_name"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                ?? formatModelName(loadingID, isLlamaCpp: loadingBackend["backend"]?.string != nil)
            return ModelDisplay(primary: name, detail: "Loading…", accent: .emphasis)
        }

        // 3. Loaded models: if both backends have loaded models, prefer newer last_request_at (tie -> llamacpp).
        let loadedBackends = backends.filter { !(valueArr($0["loaded_model_ids"]) ?? []).isEmpty }
        if !loadedBackends.isEmpty {
            let chosen: [String: Value]
            if loadedBackends.count == 1 {
                chosen = loadedBackends[0]
            } else {
                let d0 = parseISODate(loadedBackends[0]["last_request_at"]?.string)
                let d1 = parseISODate(loadedBackends[1]["last_request_at"]?.string)
                switch (d0, d1) {
                case let (.some(a), .some(b)):
                    chosen = b > a ? loadedBackends[1] : loadedBackends[0]
                case (.none, .some):
                    chosen = loadedBackends[1]
                default:
                    chosen = loadedBackends[0]
                }
            }
            let name = resolveModelName(from: chosen) ?? "Loaded"
            if let rates = rateDetail(chosen, allowEmpty: false) {
                return ModelDisplay(primary: name, detail: rates, accent: .emphasis)
            }
            return ModelDisplay(primary: name, detail: "Loaded", accent: .muted)
        }

        // 4. Server up, nothing loaded.
        if backends.contains(where: { $0["server_up"]?.bool == true }) {
            return ModelDisplay(primary: "None loaded", detail: "Idle", accent: .muted)
        }
        return nil
    }

    private func resolveModelName(from backend: [String: Value]) -> String? {
        if let display = backend["display_name"]?.string, !display.isEmpty {
            return display
        }
        let isLlamaCpp = backend["backend"]?.string != nil
        if let active = backend["active_model_id"]?.string, !active.isEmpty {
            return formatModelName(active, isLlamaCpp: isLlamaCpp)
        }
        if let first = valueArr(backend["loaded_model_ids"])?.first?.string, !first.isEmpty {
            return formatModelName(first, isLlamaCpp: isLlamaCpp)
        }
        return nil
    }

    private func formatModelName(_ id: String, isLlamaCpp: Bool) -> String {
        let last = id.components(separatedBy: "/").last ?? id
        if isLlamaCpp {
            return last.hasSuffix(".gguf") ? String(last.dropLast(5)) : last
        }
        return shortModelName(id)
    }

    private func parseISODate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    /// `Read <num> · Write <num>`; N/A when a side isn't available yet.
    /// Read ≈ promptTokens/TTFT; Write = LM Studio decode rate.
    private func rateDetail(_ lm: [String: Value], allowEmpty: Bool) -> String? {
        let read = lm["prompt_tokens_per_sec"]?.double
        let write = lm["tokens_per_sec"]?.double
        if read == nil, write == nil, !allowEmpty { return nil }
        let readText = read.map { String(format: "%.0f", $0) } ?? "N/A"
        let writeText = write.map { String(format: "%.1f", $0) } ?? "N/A"
        return "Read \(readText) · Write \(writeText)"
    }

    private func cpuText() -> String? {
        guard let cpu = metrics(snapshot["cpu"]),
              let util = cpu["utilization_pct"]?.double else { return nil }
        return String(format: "%.0f%%", util)
    }

    private func memoryText() -> String? {
        guard let memory = metrics(snapshot["memory"]),
              let total = memory["total_bytes"]?.double,
              let used = memory["used_bytes"]?.double else { return nil }
        let pct = (used / total) * 100
        return String(format: "%.0f%%  %@/%@", pct, formatBytesShort(used), formatBytesShort(total))
    }

    private func gpuText() -> String? {
        guard let gpu = metrics(snapshot["gpu"]) else { return nil }
        var parts: [String] = []
        if let util = gpu["utilization_pct"]?.double {
            parts.append(String(format: "%.0f%%", util))
        }
        if let inUse = gpu["gpu_mem_in_use_bytes"]?.double {
            parts.append(formatBytes(inUse))
        } else if let alloc = gpu["gpu_mem_alloc_bytes"]?.double {
            parts.append(formatBytes(alloc))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private func tempText() -> String? {
        guard let smc = metrics(snapshot["smc"]) else { return nil }
        var parts: [String] = []
        if let cpu = smc["cpu_temp_avg_c"]?.double {
            parts.append(String(format: "CPU %.0f°", cpu))
        }
        if let gpu = smc["gpu_temp_avg_c"]?.double {
            parts.append(String(format: "GPU %.0f°", gpu))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private func batteryText() -> String? {
        guard let battery = metrics(snapshot["battery"]) else { return nil }
        var parts: [String] = []
        if let health = battery["health_pct"]?.double {
            parts.append(String(format: "%.0f%% health", health))
        }
        if let cycles = battery["cycle_count"]?.int {
            parts.append("\(cycles) cy")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private func shortModelName(_ id: String) -> String {
        let last = id.components(separatedBy: "/").last ?? id
        return last.components(separatedBy: "-").first ?? last
    }

    private func formatBytes(_ bytes: Double) -> String {
        let abs = max(bytes, 0)
        if abs >= 1_073_741_824 { return String(format: "%.1f GB", abs / 1_073_741_824.0) }
        if abs >= 1_048_576 { return String(format: "%.0f MB", abs / 1_048_576) }
        if abs >= 1_024 { return String(format: "%.0f KB", abs / 1_024.0) }
        return "\(Int(abs)) B"
    }

    /// Compact byte label for tight tiles (e.g. "55/64 GB").
    private func formatBytesShort(_ bytes: Double) -> String {
        let abs = max(bytes, 0)
        if abs >= 1_073_741_824 {
            let gb = abs / 1_073_741_824.0
            return gb >= 10 ? String(format: "%.0f GB", gb) : String(format: "%.1f GB", gb)
        }
        if abs >= 1_048_576 { return String(format: "%.0f MB", abs / 1_048_576) }
        return formatBytes(abs)
    }
}

// MARK: - ModelHeaderView (full-width band, not a card)

private final class ModelHeaderView: NSView {

    enum Accent { case normal, emphasis, muted }

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let divider = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: "brain.head.profile", accessibilityDescription: "Model")

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        let left = NSStackView(views: [iconView, nameLabel])
        left.orientation = .horizontal
        left.alignment = .centerY
        left.spacing = 8

        let row = NSStackView(views: [left, statusLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 22),
            iconView.heightAnchor.constraint(equalToConstant: 22),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 10),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        applyDivider()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDivider()
    }

    func configure(name: String, status: String, accent: Accent) {
        nameLabel.stringValue = name
        statusLabel.stringValue = status
        switch accent {
        case .normal:
            statusLabel.textColor = .secondaryLabelColor
            iconView.contentTintColor = .secondaryLabelColor
        case .emphasis:
            statusLabel.textColor = .systemTeal
            iconView.contentTintColor = .systemTeal
        case .muted:
            statusLabel.textColor = .tertiaryLabelColor
            iconView.contentTintColor = .tertiaryLabelColor
        }
    }

    private func applyDivider() {
        var color = NSColor.labelColor.withAlphaComponent(0.1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.withAlphaComponent(0.1)
        }
        divider.layer?.backgroundColor = color.cgColor
    }
}

// MARK: - MetricCardView

private final class MetricCardView: NSView {

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        // Value sits on its own row under the icon+title so long strings use the full tile width.
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.maximumNumberOfLines = 1
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.setContentHuggingPriority(.defaultHigh, for: .vertical)

        let header = NSStackView(views: [iconView, titleLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        let stack = NSStackView(views: [header, valueLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            valueLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        applyFill()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFill()
    }

    func configure(symbol: String, title: String, value: String) {
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: title)
        titleLabel.stringValue = title
        valueLabel.stringValue = value
    }

    private func applyFill() {
        var fill = NSColor.labelColor.withAlphaComponent(0.05)
        var stroke = NSColor.labelColor.withAlphaComponent(0.08)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = NSColor.labelColor.withAlphaComponent(0.05)
            stroke = NSColor.labelColor.withAlphaComponent(0.08)
        }
        layer?.backgroundColor = fill.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = stroke.cgColor
    }
}
