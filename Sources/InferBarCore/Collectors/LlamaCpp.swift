import Foundation

/// llama.cpp local-server poller + live inference metrics.
///
/// Primary mode (`llama-swap` on `LLAMACPP_URL`, default `http://127.0.0.1:8080`):
/// 1. Polls `GET /running` for currently loaded/starting models (1.5 s timeout).
/// 2. Merges perf fields from `LlamaCppStreamMonitor.shared.snapshotPerf(...)`,
///    falling back to `GET /api/metrics/activity?limit=5` for one-shot CLI usage.
///
/// Fallback mode (standalone `llama-server` without `llama-swap`):
/// If `/running` returns HTTP 404, queries `GET /v1/models` and best-effort
/// `GET /metrics` (Prometheus) without ever calling `/props`.
public final class LlamaCppCollector: Collector {
    public let name = "llamacpp"
    public let interval: TimeInterval = 5.0

    public init() {}

    public func sample() -> Metrics? {
        let base = LlamaCppStreamMonitor.resolvedBaseURL
        guard let runningResp = httpGet(urlString: base + "/running", timeout: 1.5) else {
            return nil
        }

        if runningResp.statusCode == 200,
           let root = try? JSONSerialization.jsonObject(with: runningResp.data) as? [String: Any],
           let running = root["running"] as? [[String: Any]] {
            return sampleLlamaSwap(base: base, running: running)
        }

        if runningResp.statusCode == 404 {
            return sampleStandaloneLlamaServer(base: base)
        }

        return nil
    }

    // MARK: - llama-swap mode

    private func sampleLlamaSwap(base: String, running: [[String: Any]]) -> Metrics {
        var m: Metrics = [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("llama-swap")
        ]

        var loaded: [String] = []
        var loading: [String] = []
        var proxies: [String: String] = [:]
        var runningNames: [String: String] = [:]
        for entry in running {
            guard let model = entry["model"] as? String, !model.isEmpty else { continue }
            if let proxy = entry["proxy"] as? String, !proxy.isEmpty {
                proxies[model] = proxy
            }
            if let friendly = entry["name"] as? String, !friendly.isEmpty {
                runningNames[model] = friendly
            }
            let state = entry["state"] as? String
            if state == "starting" {
                loading.append(model)
            } else if state == nil || state == "ready" {
                loaded.append(model)
            }
        }

        if !loaded.isEmpty {
            m["loaded_models"] = .arr(loaded.map { .str($0) })
            m["loaded_model_ids"] = .arr(loaded.map { .str($0) })
            if let friendly = LlamaCppStreamMonitor.shared.displayName(for: loaded[0]) ?? runningNames[loaded[0]] {
                m["display_name"] = .str(friendly)
            }
            if let proxy = proxies[loaded[0]] {
                LlamaCppStreamMonitor.shared.pollSlotsIfNeeded(proxyURL: proxy, modelID: loaded[0])
            }
        }
        if !loading.isEmpty {
            m["loading_models"] = .arr(loading.map { .str($0) })
            if loaded.isEmpty,
               let friendly = LlamaCppStreamMonitor.shared.displayName(for: loading[0]) ?? runningNames[loading[0]] {
                m["display_name"] = .str(friendly)
            }
        }

        if let perf = LlamaCppStreamMonitor.shared.snapshotPerf(loadedModels: loaded)
            ?? LlamaCppStreamMonitor.fetchLatestActivitySync(baseURL: base, preferredModels: loaded, ttl: 1800) {
            m.merge(perf) { _, new in new }
        }

        if let active = m["active_model_id"]?.string, !active.isEmpty,
           let friendly = LlamaCppStreamMonitor.shared.displayName(for: active) ?? runningNames[active] {
            m["display_name"] = .str(friendly)
        }

        return m
    }

    // MARK: - Standalone llama-server fallback

    private func sampleStandaloneLlamaServer(base: String) -> Metrics? {
        guard let modelsResp = httpGet(urlString: base + "/v1/models", timeout: 1.5),
              modelsResp.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: modelsResp.data) as? [String: Any] else {
            return nil
        }

        var loaded: [String] = []
        if let data = root["data"] as? [[String: Any]] {
            loaded = data.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
        } else if let models = root["models"] as? [[String: Any]] {
            loaded = models.compactMap { ($0["name"] as? String) ?? ($0["model"] as? String) }.filter { !$0.isEmpty }
        }

        var m: Metrics = [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("llama-server")
        ]

        if !loaded.isEmpty {
            m["loaded_models"] = .arr(loaded.map { .str($0) })
            m["loaded_model_ids"] = .arr(loaded.map { .str($0) })
            LlamaCppStreamMonitor.shared.pollSlotsIfNeeded(proxyURL: base, modelID: loaded[0])
            if let perf = LlamaCppStreamMonitor.shared.snapshotPerf(loadedModels: loaded) {
                m.merge(perf) { _, new in new }
            }
        }

        if let metricsResp = httpGet(urlString: base + "/metrics", timeout: 0.8),
           metricsResp.statusCode == 200,
           let text = String(data: metricsResp.data, encoding: .utf8) {
            let parsed = parsePrometheusMetrics(text)
            m.merge(parsed) { _, new in new }
        }

        return m
    }

    private func parsePrometheusMetrics(_ text: String) -> Metrics {
        var m: Metrics = [:]
        var hasData = false
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let value = extractPrometheusValue(from: line) else { continue }

            if line.hasPrefix("llamacpp:prompt_tokens_seconds") {
                if value > 0 { m["prompt_tokens_per_sec"] = .num(rounded(value, 1)) }
                hasData = true
            } else if line.hasPrefix("llamacpp:predicted_tokens_seconds") {
                if value > 0 { m["tokens_per_sec"] = .num(rounded(value, 1)) }
                hasData = true
            } else if line.hasPrefix("llamacpp:requests_processing") {
                m["inference_active"] = .bool(value > 0)
                m["in_flight_requests"] = .num(value)
                hasData = true
            }
        }
        if hasData {
            m["source"] = .str("llama-server-metrics")
        }
        return m
    }

    private func extractPrometheusValue(from line: String) -> Double? {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2 else { return nil }
        return Double(parts.last!)
    }

    // MARK: - HTTP helper

    private struct HTTPResponse {
        let statusCode: Int
        let data: Data
    }

    private func httpGet(urlString: String, timeout: TimeInterval) -> HTTPResponse? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout

        let sem = DispatchSemaphore(value: 0)
        var out: HTTPResponse?
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse {
                out = HTTPResponse(statusCode: http.statusCode, data: data ?? Data())
            }
            sem.signal()
        }
        task.resume()
        guard sem.wait(timeout: .now() + timeout + 0.5) == .success else {
            task.cancel()
            return nil
        }
        return out
    }
}
