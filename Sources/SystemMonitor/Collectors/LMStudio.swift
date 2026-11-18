import Foundation

/// LM Studio local-server poller: GET localhost:1234/api/v1/models (~2 s timeout).
/// Returns nil when the server is down — the UI hides the module (plan §5).
final class LMStudioCollector: Collector {
    let name = "lmstudio"
    let interval: TimeInterval = 5.0

    func sample() -> Metrics? {
        // Base URL overridable via LMSTUDIO_URL (xbar .vars.json or plain env).
        var base = ProcessInfo.processInfo.environment["LMSTUDIO_URL"] ?? "http://localhost:1234"
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/api/v1/models") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        // Synchronous on purpose for the M1 CLI (completion handler + semaphore;
        // URLSession's sync data(with:) is gone in this SDK). Make async when the GUI lands.
        let sem = DispatchSemaphore(value: 0)
        var body: Data?
        let task = URLSession.shared.dataTask(with: req) { d, _, _ in body = d; sem.signal() }
        task.resume()
        guard sem.wait(timeout: .now() + 2.5) == .success, let data = body,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              // LM Studio's native endpoint (not the OpenAI-compat /v1/models):
              // {"models": [{"key": ..., "loaded_instances": [...]}, ...]}
              let models = root["models"] as? [[String: Any]] else { return nil }

        var m: Metrics = [:]
        m["server_up"] = .bool(true)
        m["model_count"] = .num(Double(models.count))
        let loaded = models.compactMap { ($0["loaded_instances"] as? [Any])?.isEmpty == false ? $0["key"] as? String : nil }
        if !loaded.isEmpty { m["loaded_model_ids"] = .arr(loaded.map { .str($0) }) }
        return m
    }
}
