import Foundation

/// LM Studio local-server poller + live inference metrics.
///
/// The collector does two things on each `sample()` call:
/// 1. Polls `GET /api/v1/models` for loaded models (2 s timeout).
/// 2. Merges perf fields from `LMStudioStreamMonitor.shared.snapshotPerf()`.
///    Perf is additive — it does not affect the models poll result.
///
/// The stream monitor runs a long-lived background subprocess (`lms log stream`)
/// that parses NDJSON events and keeps an atomic cache file on disk.  On each
/// sample the collector reads from that cache (zero idle overhead: no spawn).

public final class LMStudioCollector: Collector {
    public let name = "lmstudio"
    public let interval: TimeInterval = 5.0

    public init() {}

    public func sample() -> Metrics? {
        // ── 1. Models poll (2 s timeout) ────────────────────────────────
        var base = ProcessInfo.processInfo.environment["LMSTUDIO_URL"] ?? "http://localhost:1234"
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/api/v1/models") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0

        let sem = DispatchSemaphore(value: 0)
        var body: Data?
        let task = URLSession.shared.dataTask(with: req) { d, _, _ in body = d; sem.signal() }
        task.resume()
        guard sem.wait(timeout: .now() + 2.5) == .success,
              let data = body,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else { return nil }

        // ── 2. Build base metrics (always when server up) ───────────────
        var m: Metrics = [:]
        m["online"] = .bool(true)
        m["server_up"] = .bool(true)                            // keep for backward compat
        m["model_count"] = .num(Double(models.count))

        let loaded = models.compactMap { ($0["loaded_instances"] as? [Any])?.isEmpty == false ? $0["key"] as? String : nil }
        if !loaded.isEmpty {
            m["loaded_model_ids"] = .arr(loaded.map { .str($0) })  // backward compat with ContentView.swift
            m["loaded_models"]    = .arr(loaded.map { .str($0) })  // preferred name per plan
        }

        // ── 3. Merge perf from stream monitor (additive, may be nil) ───
        if let perf = LMStudioStreamMonitor.shared.snapshotPerf() {
            m.merge(perf) { _, new in new }
        }

        return m
    }
}
