import AppKit

/// Compact popover: full-width model header + matching icon metric tiles.
/// Battery percent is intentionally omitted (system menu bar already shows it).
final class PopoverContentViewController: NSViewController {

    private var snapshot: [String: Value] = [:]

    var onQuit: (() -> Void)?
    var onOpenActivityMonitor: (() -> Void)?
    var onSetChargeLimit: ((Int) -> Void)?
    var onSetStaysAwakeWithLidClosed: ((Bool) -> Void)?

    private let rootStack = NSStackView()
    private let modelHeader = ModelHeaderView()
    private let gridStack = NSStackView()
    private let memoryCard = MemoryCardView()
    private let ioRow = NSStackView()
    private let powerCard = PowerCardView()
    private let footer = PopoverFooterView()
    private var tiles: [String: MetricCardView] = [:]

    private let tileOrder = ["cpu", "gpu", "temp", "battery"]
    private let ioOrder = ["disk", "network"]
    private static let popoverWidth: CGFloat = 400
    private static let sidePad: CGFloat = 12

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 380))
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

        memoryCard.isHidden = true
        memoryCard.translatesAutoresizingMaskIntoConstraints = false
        memoryCard.setContentHuggingPriority(.required, for: .vertical)
        memoryCard.setContentCompressionResistancePriority(.required, for: .vertical)
        rootStack.addArrangedSubview(memoryCard)
        memoryCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        ioRow.orientation = .horizontal
        ioRow.distribution = .fillEqually
        ioRow.spacing = 8
        ioRow.alignment = .top
        ioRow.translatesAutoresizingMaskIntoConstraints = false
        for key in ioOrder {
            ioRow.addArrangedSubview(makeTile(key: key))
        }
        ioRow.isHidden = true
        rootStack.addArrangedSubview(ioRow)
        ioRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        powerCard.isHidden = true
        powerCard.onSetChargeLimit = { [weak self] in self?.onSetChargeLimit?($0) }
        powerCard.onSetStaysAwakeWithLidClosed = { [weak self] in self?.onSetStaysAwakeWithLidClosed?($0) }
        powerCard.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(powerCard)
        powerCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        footer.onQuit = { [weak self] in self?.onQuit?() }
        footer.onOpenActivityMonitor = { [weak self] in self?.onOpenActivityMonitor?() }
        footer.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        self.view = root
        preferredContentSize = NSSize(width: Self.popoverWidth, height: 380)
    }

    /// `isStale` keeps the layout but blanks the readings, so old numbers aren't
    /// shown as current while new ones are being sampled.
    func update(snapshot: [String: Value], isStale: Bool = false) {
        loadViewIfNeeded() // `refresh` fills views that `loadView` creates
        self.snapshot = snapshot
        refresh()
        for section in [modelHeader, gridStack, memoryCard, ioRow, powerCard] {
            section.alphaValue = isStale ? 0 : 1
        }
    }

    /// Power settings are read on their own whenever the popover opens, so they
    /// are current even while the other readings are still blanked.
    func updatePower(state: PowerState, status: PowerController.Status) {
        loadViewIfNeeded()
        powerCard.configure(state: state, status: status)
        powerCard.isHidden = !state.hasControls
        powerCard.alphaValue = 1
        preferredContentSize = NSSize(width: Self.popoverWidth, height: intrinsicPopoverHeight())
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
        case "gpu": return "GPU"
        case "temp": return "Temp"
        case "battery": return "Battery"
        case "disk": return "Disk"
        case "network": return "Network"
        default: return key
        }
    }

    private func symbolFor(_ key: String) -> String {
        switch key {
        case "cpu": return "cpu"
        case "gpu": return "square.3.layers.3d"
        case "temp": return "thermometer.medium"
        case "battery": return "battery.100"
        case "disk": return "internaldrive"
        case "network": return "network"
        default: return "circle"
        }
    }

    private struct TileContent {
        let value: String
        var subtitle: String? = nil
        var subtitleColor: NSColor = .tertiaryLabelColor
    }

    private func refresh() {
        if let model = modelDisplay() {
            modelHeader.configure(
                name: model.primary,
                status: model.status,
                rates: model.rates,
                memory: model.memory,
                memoryColor: model.memoryColor,
                accent: model.accent
            )
            modelHeader.isHidden = false
        } else {
            modelHeader.isHidden = true
        }

        setTile("cpu", content: cpuContent())
        setTile("gpu", content: gpuContent())
        setTile("temp", content: tempContent())
        setTile("battery", content: batteryContent())
        setTile("disk", content: diskContent())
        setTile("network", content: networkContent())

        if let memory = metrics(snapshot["memory"]), memory["total_bytes"]?.double != nil {
            let topMem = valueArr(metrics(snapshot["processes"])?["top_mem"]) ?? []
            memoryCard.configure(with: memory, topProcesses: topMem)
            memoryCard.isHidden = false
        } else {
            memoryCard.isHidden = true
        }

        for case let row as NSStackView in gridStack.arrangedSubviews {
            let cards = row.arrangedSubviews.compactMap { $0 as? MetricCardView }
            row.isHidden = cards.allSatisfy(\.isHidden)
        }
        let ioCards = ioRow.arrangedSubviews.compactMap { $0 as? MetricCardView }
        ioRow.isHidden = ioCards.allSatisfy(\.isHidden)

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

    private func setTile(_ key: String, content: TileContent?) {
        guard let tile = tiles[key] else { return }
        if let content {
            tile.configure(
                symbol: symbolFor(key),
                title: titleFor(key),
                value: content.value,
                subtitle: content.subtitle,
                subtitleColor: content.subtitleColor
            )
            tile.isHidden = false
        } else {
            tile.isHidden = true
        }
    }

    // MARK: - Metric formatters

    private struct ModelDisplay {
        let primary: String
        let status: String
        let rates: String?
        let memory: String?
        let memoryColor: NSColor
        let accent: ModelHeaderView.Accent
    }

    private func modelDisplay() -> ModelDisplay? {
        let backends = [metrics(snapshot["omlx"]), metrics(snapshot["llamacpp"])].compactMap { $0 }
        guard !backends.isEmpty else { return nil }

        // 1. Prefer any backend actively running inference (oMLX first).
        if let activeBackend = backends.first(where: { $0["inference_active"]?.bool == true }) {
            let name = resolveModelName(from: activeBackend) ?? "Active"
            let phase = activeBackend["inference_phase"]?.string
            let status = (phase == "prefilling") ? "Prefilling" : "Generating"
            let rates = rateDetail(activeBackend, allowEmpty: true)
            let mem = memoryDetail(activeBackend, isLoading: false)
            return ModelDisplay(
                primary: name,
                status: status,
                rates: rates,
                memory: mem.text,
                memoryColor: mem.color,
                accent: .emphasis
            )
        }

        // 2. Next, any backend currently starting/loading a model.
        if let loadingBackend = backends.first(where: { !(valueArr($0["loading_models"]) ?? []).isEmpty }),
           let loadingID = valueArr(loadingBackend["loading_models"])?.first?.string {
            let name = loadingBackend["display_name"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                ?? formatModelName(loadingID)
            let mem = memoryDetail(loadingBackend, isLoading: true)
            return ModelDisplay(
                primary: name,
                status: "Loading…",
                rates: nil,
                memory: mem.text,
                memoryColor: mem.color,
                accent: .emphasis
            )
        }

        // 3. Loaded models: if both backends have loaded models, prefer newer last_request_at (tie -> oMLX).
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
            let rates = rateDetail(chosen, allowEmpty: false)
            let mem = memoryDetail(chosen, isLoading: false)
            return ModelDisplay(
                primary: name,
                status: "Idle",
                rates: rates,
                memory: mem.text,
                memoryColor: mem.color,
                accent: .normal
            )
        }

        // 4. Server up, nothing loaded.
        if backends.contains(where: { $0["server_up"]?.bool == true }) {
            return ModelDisplay(
                primary: "None loaded",
                status: "Idle",
                rates: nil,
                memory: nil,
                memoryColor: .secondaryLabelColor,
                accent: .muted
            )
        }
        return nil
    }

    private func resolveModelName(from backend: [String: Value]) -> String? {
        let baseName: String?
        if let display = backend["display_name"]?.string, !display.isEmpty {
            baseName = display
        } else if let active = backend["active_model_id"]?.string, !active.isEmpty {
            baseName = formatModelName(active)
        } else if let first = valueArr(backend["loaded_model_ids"])?.first?.string, !first.isEmpty {
            baseName = formatModelName(first)
        } else {
            baseName = nil
        }
        guard let baseName else { return nil }
        let loadedCount = valueArr(backend["loaded_model_ids"])?.count ?? 0
        if loadedCount > 1 {
            return "\(baseName) (+\(loadedCount - 1))"
        }
        return baseName
    }

    private func formatModelName(_ id: String) -> String {
        let last = id.components(separatedBy: "/").last ?? id
        return last.hasSuffix(".gguf") ? String(last.dropLast(5)) : last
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

    /// `Read <num> · Write <num> tok/s`; N/A when a side isn't available yet.
    private func rateDetail(_ backend: [String: Value], allowEmpty: Bool) -> String? {
        let read = backend["prompt_tokens_per_sec"]?.double
        let write = backend["tokens_per_sec"]?.double
        if read == nil, write == nil, !allowEmpty { return nil }
        let readText = read.map { String(format: "%.0f", $0) } ?? "N/A"
        let writeText = write.map { String(format: "%.1f", $0) } ?? "N/A"
        return "Read \(readText) · Write \(writeText) tok/s"
    }

    private func memoryDetail(
        _ backend: [String: Value],
        isLoading: Bool
    ) -> (text: String?, color: NSColor) {
        let pressure = backend["memory_pressure"]?.string
        let color: NSColor
        switch pressure {
        case "hard": color = .systemRed
        case "soft": color = .systemOrange
        default: color = .secondaryLabelColor
        }

        if isLoading {
            let est = backend["model_memory_bytes"]?.double ?? backend["memory_used_bytes"]?.double
            guard let est, est > 0 else { return (nil, color) }
            return ("~\(formatBytes(est))", color)
        }

        let used = backend["memory_used_bytes"]?.double ?? backend["model_memory_bytes"]?.double
        guard let used, used > 0 else { return (nil, color) }

        if let maxMem = backend["memory_max_bytes"]?.double, maxMem > 0 {
            if used >= 1_073_741_824 && maxMem >= 1_073_741_824 {
                let text = String(format: "%.1f / %@", used / 1_073_741_824.0, formatBytesShort(maxMem))
                return (text, color)
            }
            return ("\(formatBytes(used)) / \(formatBytesShort(maxMem))", color)
        }
        return (formatBytes(used), color)
    }

    private func cpuContent() -> TileContent? {
        guard let cpu = metrics(snapshot["cpu"]),
              let util = cpu["utilization_pct"]?.double else { return nil }
        var subtitle: String?
        if let l1 = cpu["load_1m"]?.double,
           let l5 = cpu["load_5m"]?.double,
           let l15 = cpu["load_15m"]?.double {
            subtitle = String(format: "Load %.1f · %.1f · %.1f", l1, l5, l15)
        }
        return TileContent(value: String(format: "%.0f%%", util), subtitle: subtitle)
    }

    private func gpuContent() -> TileContent? {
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
        guard !parts.isEmpty else { return nil }

        var subParts: [String] = []
        if gpu["gpu_mem_in_use_bytes"]?.double != nil,
           let alloc = gpu["gpu_mem_alloc_bytes"]?.double {
            subParts.append("\(formatBytes(alloc)) alloc")
        }
        if let cores = gpu["gpu_cores"]?.int {
            subParts.append("\(cores)c")
        }
        return TileContent(
            value: parts.joined(separator: "  "),
            subtitle: subParts.isEmpty ? nil : subParts.joined(separator: " · ")
        )
    }

    private func tempContent() -> TileContent? {
        guard let smc = metrics(snapshot["smc"]) else { return nil }
        var parts: [String] = []
        if let cpu = smc["cpu_temp_avg_c"]?.double {
            parts.append(String(format: "CPU %.0f°", cpu))
        }
        if let gpu = smc["gpu_temp_avg_c"]?.double {
            parts.append(String(format: "GPU %.0f°", gpu))
        }
        guard !parts.isEmpty else { return nil }

        var subParts: [String] = []
        if let watts = smc["system_power_watts"]?.double {
            subParts.append(String(format: "%.0f W", watts))
        }
        var subColor: NSColor = .tertiaryLabelColor
        if let tp = smc["thermal_pressure_level"]?.int {
            switch tp {
            case 0:
                subParts.append("Nominal")
            case 1:
                subParts.append("Moderate")
                subColor = .systemYellow
            case 2:
                subParts.append("Heavy")
                subColor = .systemOrange
            case 3:
                subParts.append("Trapping")
                subColor = .systemRed
            case 4:
                subParts.append("Sleeping")
                subColor = .systemRed
            default:
                break
            }
        }
        return TileContent(
            value: parts.joined(separator: "  "),
            subtitle: subParts.isEmpty ? nil : subParts.joined(separator: " · "),
            subtitleColor: subColor
        )
    }

    private func batteryContent() -> TileContent? {
        guard let battery = metrics(snapshot["battery"]) else { return nil }
        var parts: [String] = []
        if let health = battery["health_pct"]?.double {
            parts.append(String(format: "%.0f%% health", health))
        }
        if let cycles = battery["cycle_count"]?.int {
            parts.append("\(cycles) cy")
        }
        guard !parts.isEmpty else { return nil }

        let isCharging = battery["is_charging"]?.bool == true
        let onAC = battery["external_connected"]?.bool == true
        var subParts: [String] = [isCharging ? "Charging" : (onAC ? "AC power" : "On battery")]
        if let w = battery["power_watts"]?.double, abs(w) >= 0.5 {
            subParts.append(String(format: "%+.0f W", w))
        }
        return TileContent(value: parts.joined(separator: "  "), subtitle: subParts.joined(separator: " · "))
    }

    private func diskContent() -> TileContent? {
        guard let disk = metrics(snapshot["disk"]),
              let usedPct = disk["used_pct"]?.double else { return nil }
        var sub: String?
        if let r = disk["read_bytes_per_s"]?.double, let w = disk["write_bytes_per_s"]?.double {
            sub = "R \(formatRate(r)) · W \(formatRate(w))"
        } else if let free = disk["free_bytes"]?.double {
            sub = "\(formatBytes(free)) free"
        }
        return TileContent(value: String(format: "%.0f%% used", usedPct), subtitle: sub)
    }

    private func networkContent() -> TileContent? {
        guard let net = metrics(snapshot["network"]) else { return nil }
        guard let rx = net["rx_bytes_per_s"]?.double,
              let tx = net["tx_bytes_per_s"]?.double else {
            if let rssi = net["wifi_rssi_dbm"]?.int {
                let ssid = net["wifi_ssid"]?.string ?? ""
                return TileContent(value: ssid.isEmpty ? "Wi-Fi" : ssid, subtitle: "\(rssi) dBm")
            }
            return nil
        }
        var subParts: [String] = []
        if let ssid = net["wifi_ssid"]?.string, !ssid.isEmpty {
            subParts.append(ssid)
        }
        if let rssi = net["wifi_rssi_dbm"]?.int {
            subParts.append("Wi-Fi \(rssi) dBm")
        }
        return TileContent(
            value: "↓ \(formatRate(rx))  ↑ \(formatRate(tx))",
            subtitle: subParts.isEmpty ? nil : subParts.joined(separator: " · ")
        )
    }
}

private func formatBytes(_ bytes: Double) -> String {
    let abs = max(bytes, 0)
    if abs >= 1_073_741_824 { return String(format: "%.1f GB", abs / 1_073_741_824.0) }
    if abs >= 1_048_576 { return String(format: "%.0f MB", abs / 1_048_576.0) }
    if abs >= 1_024 { return String(format: "%.0f KB", abs / 1_024.0) }
    return "\(Int(abs)) B"
}

/// Compact byte label for tight headers (e.g. "55/64 GB").
private func formatBytesShort(_ bytes: Double) -> String {
    let abs = max(bytes, 0)
    if abs >= 1_073_741_824 {
        let gb = abs / 1_073_741_824.0
        return gb >= 10 ? String(format: "%.0f GB", gb) : String(format: "%.1f GB", gb)
    }
    if abs >= 1_048_576 { return String(format: "%.0f MB", abs / 1_048_576.0) }
    return formatBytes(abs)
}

private func formatRate(_ bytesPerSec: Double) -> String {
    "\(formatBytes(bytesPerSec))/s"
}

// MARK: - ModelHeaderView (full-width band, not a card)

private final class ModelHeaderView: NSView {

    enum Accent { case normal, emphasis, muted }

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let detailRow = NSStackView()
    private let rateLabel = NSTextField(labelWithString: "")
    private let memoryLabel = NSTextField(labelWithString: "")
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
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let left = NSStackView(views: [iconView, nameLabel])
        left.orientation = .horizontal
        left.alignment = .centerY
        left.spacing = 8

        let topRow = NSStackView(views: [left, statusLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.distribution = .fill
        topRow.spacing = 10
        topRow.translatesAutoresizingMaskIntoConstraints = false

        rateLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        rateLabel.textColor = .secondaryLabelColor
        rateLabel.lineBreakMode = .byTruncatingTail
        rateLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        memoryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        memoryLabel.textColor = .secondaryLabelColor
        memoryLabel.alignment = .right
        memoryLabel.setContentHuggingPriority(.required, for: .horizontal)
        memoryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        detailRow.orientation = .horizontal
        detailRow.alignment = .centerY
        detailRow.distribution = .fill
        detailRow.spacing = 8
        detailRow.edgeInsets = NSEdgeInsets(top: 0, left: 30, bottom: 0, right: 0)
        detailRow.addArrangedSubview(rateLabel)
        detailRow.addArrangedSubview(memoryLabel)
        detailRow.isHidden = true
        detailRow.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [topRow, detailRow])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 3
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentStack)

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 22),
            iconView.heightAnchor.constraint(equalToConstant: 22),
            contentStack.topAnchor.constraint(equalTo: topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            topRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            detailRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            divider.topAnchor.constraint(equalTo: contentStack.bottomAnchor, constant: 10),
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

    func configure(
        name: String,
        status: String,
        rates: String?,
        memory: String?,
        memoryColor: NSColor,
        accent: Accent
    ) {
        nameLabel.stringValue = name
        statusLabel.stringValue = status
        switch accent {
        case .normal:
            statusLabel.textColor = .tertiaryLabelColor
            iconView.contentTintColor = .secondaryLabelColor
            rateLabel.textColor = .secondaryLabelColor
        case .emphasis:
            statusLabel.textColor = .systemTeal
            iconView.contentTintColor = .systemTeal
            rateLabel.textColor = .systemTeal
        case .muted:
            statusLabel.textColor = .tertiaryLabelColor
            iconView.contentTintColor = .tertiaryLabelColor
            rateLabel.textColor = .tertiaryLabelColor
        }

        let hasRates = rates?.isEmpty == false
        let hasMemory = memory?.isEmpty == false
        if hasRates || hasMemory {
            rateLabel.stringValue = rates ?? ""
            rateLabel.isHidden = !hasRates && hasMemory ? false : !hasRates
            memoryLabel.stringValue = memory ?? ""
            memoryLabel.textColor = memoryColor
            memoryLabel.isHidden = !hasMemory
            detailRow.isHidden = false
        } else {
            rateLabel.stringValue = ""
            memoryLabel.stringValue = ""
            detailRow.isHidden = true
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

// MARK: - MemoryCardView (full-width RAM / compression / swap breakdown)

private final class MemoryCardView: NSView {

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "RAM")
    private let pressureDot = NSView()
    private let pressureLabel = NSTextField(labelWithString: "")
    private let usageLabel = NSTextField(labelWithString: "—")
    private let barView = MemoryBarView()

    private let appItem = MemoryStatItem(title: "App", dotColor: .systemBlue)
    private let wiredItem = MemoryStatItem(title: "Wired", dotColor: .systemOrange)
    private let cachedItem = MemoryStatItem(title: "Cached", dotColor: .systemGray)
    private let freeItem = MemoryStatItem(title: "Free", dotColor: NSColor.labelColor.withAlphaComponent(0.22))

    private let divider = NSView()
    private let compressedItem = MemoryStatItem(title: "Compressed", dotColor: .systemYellow)
    private let compressIORow = MemorySubRow(title: "Compressor I/O")
    private let swapItem = MemoryStatItem(title: "Swap", dotColor: .systemPurple)
    private let swapIORow = MemorySubRow(title: "Swap I/O")

    private let topDivider = NSView()
    private let topHeader = NSTextField(labelWithString: "Top Memory")
    private let topRows = [MemorySubRow(title: ""), MemorySubRow(title: ""), MemorySubRow(title: "")]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: "RAM")
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        pressureDot.wantsLayer = true
        pressureDot.layer?.cornerRadius = 3
        pressureDot.translatesAutoresizingMaskIntoConstraints = false

        pressureLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        pressureLabel.textColor = .secondaryLabelColor
        pressureLabel.setContentHuggingPriority(.required, for: .horizontal)

        usageLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        usageLabel.textColor = .labelColor
        usageLabel.setContentHuggingPriority(.required, for: .horizontal)

        let leftHeader = NSStackView(views: [iconView, titleLabel])
        leftHeader.orientation = .horizontal
        leftHeader.alignment = .centerY
        leftHeader.spacing = 6

        let pressureStack = NSStackView(views: [pressureDot, pressureLabel])
        pressureStack.orientation = .horizontal
        pressureStack.alignment = .centerY
        pressureStack.spacing = 4

        let rightHeader = NSStackView(views: [pressureStack, usageLabel])
        rightHeader.orientation = .horizontal
        rightHeader.alignment = .centerY
        rightHeader.spacing = 8

        let headerRow = NSStackView(views: [leftHeader, NSView(), rightHeader])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        barView.translatesAutoresizingMaskIntoConstraints = false

        let breakdownRow1 = NSStackView(views: [appItem, wiredItem])
        breakdownRow1.orientation = .horizontal
        breakdownRow1.distribution = .fillEqually
        breakdownRow1.spacing = 14
        breakdownRow1.translatesAutoresizingMaskIntoConstraints = false

        let breakdownRow2 = NSStackView(views: [cachedItem, freeItem])
        breakdownRow2.orientation = .horizontal
        breakdownRow2.distribution = .fillEqually
        breakdownRow2.spacing = 14
        breakdownRow2.translatesAutoresizingMaskIntoConstraints = false

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false

        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topHeader.font = .systemFont(ofSize: 10.5, weight: .semibold)
        topHeader.textColor = .secondaryLabelColor
        topDivider.isHidden = true
        topHeader.isHidden = true
        for r in topRows { r.isHidden = true }

        let stack = NSStackView(views: [
            headerRow,
            barView,
            breakdownRow1,
            breakdownRow2,
            divider,
            compressedItem,
            compressIORow,
            swapItem,
            swapIORow,
            topDivider,
            topHeader
        ] + topRows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.setCustomSpacing(7, after: headerRow)
        stack.setCustomSpacing(7, after: barView)
        stack.setCustomSpacing(3, after: breakdownRow1)
        stack.setCustomSpacing(6, after: breakdownRow2)
        stack.setCustomSpacing(6, after: divider)
        stack.setCustomSpacing(2, after: compressedItem)
        stack.setCustomSpacing(2, after: swapItem)
        stack.setCustomSpacing(6, after: swapIORow)
        stack.setCustomSpacing(5, after: topDivider)
        stack.setCustomSpacing(2, after: topHeader)
        for r in topRows { stack.setCustomSpacing(2, after: r) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            pressureDot.widthAnchor.constraint(equalToConstant: 6),
            pressureDot.heightAnchor.constraint(equalToConstant: 6),
            barView.heightAnchor.constraint(equalToConstant: 6),
            divider.heightAnchor.constraint(equalToConstant: 1),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),

            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            barView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            breakdownRow1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            breakdownRow2.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            compressedItem.widthAnchor.constraint(equalTo: stack.widthAnchor),
            compressIORow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            swapItem.widthAnchor.constraint(equalTo: stack.widthAnchor),
            swapIORow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            topDivider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            topHeader.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ] + topRows.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })

        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func configure(with m: [String: Value], topProcesses: [Value] = []) {
        guard let total = m["total_bytes"]?.double, total > 0 else { return }
        let used = m["used_bytes"]?.double ?? 0
        let app = m["app_bytes"]?.double ?? 0
        let wired = m["wired_bytes"]?.double ?? 0
        let compressed = m["compressed_bytes"]?.double ?? 0
        let cached = m["cached_bytes"]?.double ?? 0
        let free = m["free_bytes"]?.double ?? 0

        let pct = (used / total) * 100
        usageLabel.stringValue = String(format: "%.0f%%  %@/%@", pct, formatBytesShort(used), formatBytesShort(total))

        // Pressure badge.
        if let level = m["pressure_level"]?.int {
            let color: NSColor
            let text: String
            switch level {
            case 1:
                color = .systemGreen
                text = "Normal"
            case 2:
                color = .systemOrange
                text = "Warning"
            case 4:
                color = .systemRed
                text = "Critical"
            default:
                color = .secondaryLabelColor
                text = "Pressure"
            }
            pressureDot.layer?.backgroundColor = color.cgColor
            pressureLabel.stringValue = text
            pressureLabel.textColor = color
            pressureDot.isHidden = false
            pressureLabel.isHidden = false
        } else {
            pressureDot.isHidden = true
            pressureLabel.isHidden = true
        }

        // Stacked usage bar.
        barView.update(total: total, app: app, wired: wired, compressed: compressed, cached: cached)

        // Breakdown items.
        appItem.setValue(formatBytes(app))
        wiredItem.setValue(formatBytes(wired))
        cachedItem.setValue(formatBytes(cached))
        freeItem.setValue(formatBytes(free))

        // Compression.
        if let compBytes = m["compressed_bytes"]?.double {
            var compText = formatBytes(compBytes)
            if let rawBytes = m["uncompressed_in_compressor_bytes"]?.double, rawBytes > 0 {
                if let ratio = m["compression_ratio"]?.double, ratio > 0 {
                    compText += String(format: "  (%@ raw · %.2f×)", formatBytes(rawBytes), ratio)
                } else {
                    compText += "  (\(formatBytes(rawBytes)) raw)"
                }
            }
            compressedItem.setValue(compText)
            compressedItem.isHidden = false
        } else {
            compressedItem.isHidden = true
        }

        // Live compressor I/O (only shown when active to stay calm at idle).
        let compRate = m["compress_bytes_per_s"]?.double ?? 0
        let decompRate = m["decompress_bytes_per_s"]?.double ?? 0
        if compRate >= 65_536 || decompRate >= 65_536 {
            compressIORow.setValue("C \(formatRate(compRate)) · D \(formatRate(decompRate))", color: .secondaryLabelColor)
            compressIORow.isHidden = false
        } else {
            compressIORow.isHidden = true
        }

        // Swap usage & live swap I/O.
        if let swapTotal = m["swap_total_bytes"]?.double {
            let swapUsed = m["swap_used_bytes"]?.double ?? 0
            let swapInRate = m["swap_in_bytes_per_s"]?.double ?? 0
            let swapOutRate = m["swap_out_bytes_per_s"]?.double ?? 0
            let swapRatioOfRAM = swapUsed / total
            let pressure = m["pressure_level"]?.int ?? 1
            let dotColor: NSColor
            let valColor: NSColor
            if swapTotal == 0 || swapUsed == 0 {
                dotColor = .systemPurple.withAlphaComponent(0.55)
                valColor = .labelColor
            } else if pressure >= 4 || swapRatioOfRAM >= 0.25 {
                dotColor = .systemRed
                valColor = .systemRed
            } else if pressure == 2 || swapOutRate >= 1_048_576 || swapRatioOfRAM >= 0.10 {
                dotColor = .systemOrange
                valColor = .systemOrange
            } else {
                dotColor = .systemPurple
                valColor = .labelColor
            }
            swapItem.setDotColor(dotColor)
            if swapTotal > 0 {
                swapItem.setValue("\(formatBytes(swapUsed)) / \(formatBytes(swapTotal))", color: valColor)
            } else {
                swapItem.setValue("0 B (inactive)", color: .secondaryLabelColor)
            }
            swapItem.isHidden = false

            let encrypted = m["swap_encrypted"]?.bool == true
            var metaParts: [String] = []
            if swapInRate >= 1_024 || swapOutRate >= 1_024 {
                metaParts.append("In \(formatRate(swapInRate)) · Out \(formatRate(swapOutRate))")
            } else if swapTotal > 0 {
                metaParts.append("Idle")
            }
            if encrypted { metaParts.append("Encrypted") }
            if !metaParts.isEmpty {
                let activeColor: NSColor = swapOutRate >= 1_048_576 ? .systemOrange
                    : (swapInRate >= 1_024 || swapOutRate >= 1_024 ? .labelColor : .tertiaryLabelColor)
                swapIORow.setValue(metaParts.joined(separator: " · "), color: activeColor)
                swapIORow.isHidden = false
            } else {
                swapIORow.isHidden = true
            }
        } else {
            swapItem.isHidden = true
            swapIORow.isHidden = true
        }

        // Top 3 processes by Activity Monitor physical footprint.
        let topItems: [(String, Double)] = topProcesses.prefix(3).compactMap { v in
            guard let obj = metrics(v),
                  let name = obj["name"]?.string, !name.isEmpty,
                  let bytes = obj["mem_bytes"]?.double, bytes > 0 else { return nil }
            return (name, bytes)
        }
        let showTop = !topItems.isEmpty
        topDivider.isHidden = !showTop
        topHeader.isHidden = !showTop
        for (idx, row) in topRows.enumerated() {
            if idx < topItems.count {
                let (name, bytes) = topItems[idx]
                row.set(title: name, value: formatBytes(bytes), color: .secondaryLabelColor)
                row.isHidden = false
            } else {
                row.isHidden = true
            }
        }
    }

    private func applyAppearance() {
        var fill = NSColor.labelColor.withAlphaComponent(0.05)
        var stroke = NSColor.labelColor.withAlphaComponent(0.08)
        var line = NSColor.labelColor.withAlphaComponent(0.08)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = NSColor.labelColor.withAlphaComponent(0.05)
            stroke = NSColor.labelColor.withAlphaComponent(0.08)
            line = NSColor.labelColor.withAlphaComponent(0.08)
        }
        layer?.backgroundColor = fill.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = stroke.cgColor
        divider.layer?.backgroundColor = line.cgColor
        topDivider.layer?.backgroundColor = line.cgColor
        freeItem.setDotColor(NSColor.labelColor.withAlphaComponent(0.22))
        barView.needsDisplay = true
    }
}

private final class MemoryBarView: NSView {
    private var total: Double = 1
    private var app: Double = 0
    private var wired: Double = 0
    private var compressed: Double = 0
    private var cached: Double = 0

    func update(total: Double, app: Double, wired: Double, compressed: Double, cached: Double) {
        self.total = max(total, 1)
        self.app = max(app, 0)
        self.wired = max(wired, 0)
        self.compressed = max(compressed, 0)
        self.cached = max(cached, 0)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let r = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        track.fill()

        NSGraphicsContext.saveGraphicsState()
        track.addClip()

        let segments: [(Double, NSColor)] = [
            (app, .systemBlue),
            (wired, .systemOrange),
            (compressed, .systemYellow),
            (cached, .systemGray.withAlphaComponent(0.55))
        ]
        var x: CGFloat = 0
        for (bytes, color) in segments {
            let w = CGFloat(bytes / total) * bounds.width
            guard w > 0.5 else { continue }
            color.setFill()
            NSRect(x: x, y: 0, width: w, height: bounds.height).fill()
            x += w
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

private final class MemoryStatItem: NSView {
    private let dot = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "—")

    init(title: String, dotColor: NSColor) {
        super.init(frame: .zero)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = dotColor.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.stringValue = title
        nameLabel.font = .systemFont(ofSize: 11, weight: .medium)
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.alignment = .right
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let left = NSStackView(views: [dot, nameLabel])
        left.orientation = .horizontal
        left.alignment = .centerY
        left.spacing = 5

        let row = NSStackView(views: [left, valueLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    func setValue(_ text: String, color: NSColor = .labelColor) {
        valueLabel.stringValue = text
        valueLabel.textColor = color
    }

    func setDotColor(_ color: NSColor) {
        dot.layer?.backgroundColor = color.cgColor
    }
}

private final class MemorySubRow: NSView {
    private let nameLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")

    init(title: String) {
        super.init(frame: .zero)
        nameLabel.stringValue = title
        nameLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        nameLabel.textColor = .tertiaryLabelColor
        nameLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        valueLabel.textColor = .tertiaryLabelColor
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [nameLabel, valueLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    func setValue(_ text: String, color: NSColor = .tertiaryLabelColor) {
        valueLabel.stringValue = text
        valueLabel.textColor = color
    }

    func set(title: String, value: String, color: NSColor = .secondaryLabelColor) {
        nameLabel.stringValue = title
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.stringValue = value
        valueLabel.textColor = color
    }
}

// MARK: - PopoverFooterView

private final class PopoverFooterView: NSView {
    var onOpenActivityMonitor: (() -> Void)?
    var onQuit: (() -> Void)?

    private let divider = NSView()
    private let amButton = NSButton(title: "Activity Monitor", target: nil, action: nil)
    private let quitButton = NSButton(title: "Quit", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        for btn in [amButton, quitButton] {
            btn.isBordered = false
            btn.bezelStyle = .inline
            btn.font = .systemFont(ofSize: 11, weight: .medium)
            btn.contentTintColor = .secondaryLabelColor
            btn.target = self
        }
        amButton.action = #selector(openAM)
        quitButton.action = #selector(quit)

        let row = NSStackView(views: [amButton, NSView(), quitButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            row.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 6),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        applyDivider()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDivider()
    }

    @objc private func openAM() { onOpenActivityMonitor?() }
    @objc private func quit() { onQuit?() }

    private func applyDivider() {
        var color = NSColor.labelColor.withAlphaComponent(0.08)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.withAlphaComponent(0.08)
        }
        divider.layer?.backgroundColor = color.cgColor
    }
}

// MARK: - MetricCardView

private final class MetricCardView: NSView {

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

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

        subtitleLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        subtitleLabel.textColor = .tertiaryLabelColor
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentHuggingPriority(.defaultHigh, for: .vertical)
        subtitleLabel.isHidden = true

        let header = NSStackView(views: [iconView, titleLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        let stack = NSStackView(views: [header, valueLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setCustomSpacing(4, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            valueLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        applyFill()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFill()
    }

    func configure(
        symbol: String,
        title: String,
        value: String,
        subtitle: String? = nil,
        subtitleColor: NSColor = .tertiaryLabelColor
    ) {
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: title)
        titleLabel.stringValue = title
        valueLabel.stringValue = value
        if let subtitle, !subtitle.isEmpty {
            subtitleLabel.stringValue = subtitle
            subtitleLabel.textColor = subtitleColor
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.isHidden = true
        }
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
