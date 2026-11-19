import AppKit

/// Compact M3 popover: CPU, GPU, RAM, temp, battery health, model (+ tok/s inline).
/// Battery percent is intentionally omitted (system menu bar already shows it).
final class PopoverContentViewController: NSViewController {

    private var snapshot: [String: Value] = [:]
    private let stack = NSStackView()
    private var rowLabels: [String: NSTextField] = [:]

    private let rowOrder = ["cpu", "memory", "gpu", "temp", "battery", "model"]

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 220))
        root.wantsLayer = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14)
        ])

        for key in rowOrder {
            let row = makeRow(key: key)
            stack.addArrangedSubview(row)
            row.isHidden = true
        }

        self.view = root
        preferredContentSize = NSSize(width: 280, height: 220)
    }

    func update(snapshot: [String: Value]) {
        self.snapshot = snapshot
        refreshRows()
    }

    // MARK: Rows

    private func makeRow(key: String) -> NSView {
        let label = NSTextField(labelWithString: titleFor(key))
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let value = NSTextField(labelWithString: "—")
        value.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        value.textColor = .labelColor
        value.lineBreakMode = .byTruncatingTail
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rowLabels[key] = value

        let row = NSStackView(views: [label, value])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        row.distribution = .fill
        label.widthAnchor.constraint(equalToConstant: 64).isActive = true
        return row
    }

    private func titleFor(_ key: String) -> String {
        switch key {
        case "cpu": return "CPU"
        case "memory": return "RAM"
        case "gpu": return "GPU"
        case "temp": return "Temp"
        case "battery": return "Battery"
        case "model": return "Model"
        default: return key
        }
    }

    private func refreshRows() {
        setRow("cpu", text: cpuText())
        setRow("memory", text: memoryText())
        setRow("gpu", text: gpuText())
        setRow("temp", text: tempText())
        setRow("battery", text: batteryText())
        setRow("model", text: modelText())

        view.layoutSubtreeIfNeeded()
        let height = max(140, stack.fittingSize.height + 48)
        preferredContentSize = NSSize(width: 280, height: height)
    }

    private func setRow(_ key: String, text: String?) {
        guard let label = rowLabels[key],
              let row = label.superview else { return }
        if let text {
            label.stringValue = text
            row.isHidden = false
        } else {
            row.isHidden = true
        }
    }

    // MARK: Metric formatters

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
        return String(format: "%.0f%% · %@ / %@", pct, formatBytes(used), formatBytes(total))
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
        if let cores = gpu["gpu_cores"]?.int {
            parts.append("\(cores) cores")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func batteryText() -> String? {
        // Health only — no charge percent (menu bar already shows that).
        guard let battery = metrics(snapshot["battery"]) else { return nil }
        var parts: [String] = []
        if let health = battery["health_pct"]?.double {
            parts.append(String(format: "Health %.0f%%", health))
        }
        if let cycles = battery["cycle_count"]?.int {
            parts.append("\(cycles) cycles")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func modelText() -> String? {
        guard let lm = metrics(snapshot["lmstudio"]),
              let models = valueArr(lm["loaded_model_ids"]), !models.isEmpty,
              let fullID = models[0].string else {
            if let lm = metrics(snapshot["lmstudio"]), lm["server_up"]?.bool == true {
                return "none loaded"
            }
            return nil
        }
        // tok/s arrives on the output event, which also clears inference_active —
        // prefer a fresh rate whenever present (collector already applied TTL).
        let name = shortModelName(fullID)
        if let tps = lm["tokens_per_sec"]?.double {
            return String(format: "%@ @ %.1f tok/s", name, tps)
        }
        if lm["inference_active"]?.bool == true {
            return "\(name) · running"
        }
        return "\(name) · inactive"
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

}
