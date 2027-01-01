import Foundation

/// llama.cpp local-server poller + live inference metrics.
///
/// Primary mode (`llama-swap` on `LLAMACPP_URL`, default `http://127.0.0.1:8080`):
/// 1. Polls `GET /running` (via shared `LLMServerProbe`) for loaded/starting models.
/// 2. Yields to `OMLXCollector` when the active upstream in `llama-swap` is an
///    oMLX server (confirmed via `/health` or an oMLX `cmd` while starting),
///    never calling `/slots` against oMLX.
/// 3. For llama.cpp models, merges perf fields from `LlamaCppStreamMonitor.shared`
///    (SSE `/api/events`, `/api/metrics/activity`, and upstream `/slots`), falling
///    back to synchronous `/api/metrics/activity?limit=5` for CLI one-shot usage.
///
/// Fallback mode (standalone `llama-server` without `llama-swap`):
/// If `/running` returns HTTP 404 and `/health` is NOT oMLX, queries
/// `GET /v1/models` (rejecting `owned_by == "omlx"`) and best-effort `GET /metrics`.
public final class LlamaCppCollector: Collector {
    public let name = "llamacpp"
    public let interval: TimeInterval = 1.0

    private let enableStreamMonitor: Bool
    private let probe: LLMServerProbe
    private let httpGet: SyncHTTPGet
    private let baseURLProvider: () -> String
    private let streamMonitor: LlamaCppStreamMonitor

    public convenience init(enableStreamMonitor: Bool = false) {
        self.init(
            enableStreamMonitor: enableStreamMonitor,
            probe: .shared,
            httpGet: defaultSyncHTTPGet,
            baseURLProvider: { LlamaCppStreamMonitor.resolvedBaseURL },
            streamMonitor: .shared
        )
    }

    init(
        enableStreamMonitor: Bool,
        probe: LLMServerProbe,
        httpGet: @escaping SyncHTTPGet,
        baseURLProvider: @escaping () -> String = { LlamaCppStreamMonitor.resolvedBaseURL },
        streamMonitor: LlamaCppStreamMonitor = .shared
    ) {
        self.enableStreamMonitor = enableStreamMonitor
        self.probe = probe
        self.httpGet = httpGet
        self.baseURLProvider = baseURLProvider
        self.streamMonitor = streamMonitor
    }

    public func sample() -> Metrics? {
        let base = LLMServerProbe.normalizeBaseURL(baseURLProvider())
        let runningResult = probe.fetchLlamaSwapRunning(baseURL: base)

        switch runningResult.outcome {
        case .running(let entries):
            if enableStreamMonitor {
                streamMonitor.startIfNeeded()
            }
            return sampleLlamaSwap(base: base, entries: entries)

        case .notFound:
            if enableStreamMonitor {
                streamMonitor.stop()
            }
            // Never misidentify a direct oMLX server on :8080 as standalone llama-server.
            guard probe.detect(baseURL: base) != .omlx else {
                return nil
            }
            return sampleStandaloneLlamaServer(base: base)

        case .unavailable:
            if enableStreamMonitor {
                streamMonitor.stop()
            }
            return nil
        }
    }

    // MARK: - llama-swap mode

    private func sampleLlamaSwap(base: String, entries: [LlamaSwapRunningEntry]) -> Metrics? {
        var nonOMLXEntries: [LlamaSwapRunningEntry] = []
        var sawOMLXEntry = false

        for entry in entries {
            if isOMLXUpstream(entry) {
                sawOMLXEntry = true
                continue
            }
            nonOMLXEntries.append(entry)
        }

        // When every active llama-swap entry is served by oMLX, yield completely to
        // OMLXCollector so the snapshot reports only `"omlx"` and never polls `/slots`.
        if sawOMLXEntry && nonOMLXEntries.isEmpty {
            return nil
        }

        var m: Metrics = [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("llama-swap")
        ]

        var loaded: [String] = []
        var loading: [String] = []
        var proxies: [String: String] = [:]
        var runningNames: [String: String] = [:]
        for entry in nonOMLXEntries {
            if let proxy = entry.proxy, !proxy.isEmpty {
                proxies[entry.model] = proxy
            }
            if let friendly = entry.name, !friendly.isEmpty {
                runningNames[entry.model] = friendly
            }
            if entry.state == "starting" {
                loading.append(entry.model)
            } else if entry.state == nil || entry.state == "ready" {
                loaded.append(entry.model)
            }
        }

        if !loaded.isEmpty {
            m["loaded_models"] = .arr(loaded.map { .str($0) })
            m["loaded_model_ids"] = .arr(loaded.map { .str($0) })
            if let friendly = streamMonitor.displayName(for: loaded[0]) ?? runningNames[loaded[0]] {
                m["display_name"] = .str(friendly)
            }
            if let proxy = proxies[loaded[0]] {
                streamMonitor.pollSlotsIfNeeded(proxyURL: proxy, modelID: loaded[0])
            }
        }
        if !loading.isEmpty {
            m["loading_models"] = .arr(loading.map { .str($0) })
            if loaded.isEmpty,
               let friendly = streamMonitor.displayName(for: loading[0]) ?? runningNames[loading[0]] {
                m["display_name"] = .str(friendly)
            }
        }

        if !loaded.isEmpty {
            if let perf = streamMonitor.snapshotPerf(loadedModels: loaded)
                ?? LlamaCppStreamMonitor.fetchLatestActivitySync(baseURL: base, preferredModels: loaded, ttl: 1800) {
                m.merge(perf) { _, new in new }
            }
        }

        if let active = m["active_model_id"]?.string, !active.isEmpty,
           let friendly = streamMonitor.displayName(for: active) ?? runningNames[active] {
            m["display_name"] = .str(friendly)
        }

        return m
    }

    private func isOMLXUpstream(_ entry: LlamaSwapRunningEntry) -> Bool {
        let contextKey = "\(entry.model)|\(entry.cmd ?? "")"
        for candidate in probe.candidateUpstreamURLs(for: entry) {
            if probe.isOMLXHealthEndpoint(baseURL: candidate, contextKey: contextKey) {
                return true
            }
        }
        if entry.state == "starting", LLMServerProbe.looksLikeOMLXCommand(entry.cmd) {
            return true
        }
        return false
    }

    // MARK: - Standalone llama-server fallback

    private func sampleStandaloneLlamaServer(base: String) -> Metrics? {
        guard let modelsResp = httpGet(base + "/v1/models", [:], 1.5),
              modelsResp.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: modelsResp.data) as? [String: Any] else {
            return nil
        }

        var loaded: [String] = []
        if let data = root["data"] as? [[String: Any]] {
            // Belt-and-suspenders: never classify an oMLX server as standalone llama-server.
            if data.contains(where: { ($0["owned_by"] as? String) == "omlx" }) {
                return nil
            }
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
            streamMonitor.pollSlotsIfNeeded(proxyURL: base, modelID: loaded[0])
            if let perf = streamMonitor.snapshotPerf(loadedModels: loaded) {
                m.merge(perf) { _, new in new }
            }
        }

        if let metricsResp = httpGet(base + "/metrics", [:], 0.8),
           metricsResp.statusCode == 200,
           let text = String(data: metricsResp.data, encoding: .utf8) {
            let parsed = Self.parsePrometheusMetrics(text)
            m.merge(parsed) { _, new in new }
        }

        return m
    }

    static func parsePrometheusMetrics(_ text: String) -> Metrics {
        var m: Metrics = [:]
        var hasData = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let (metricName, value) = extractPrometheusMetric(from: line) else { continue }

            switch metricName {
            case "llamacpp:prompt_tokens_seconds":
                if value > 0 { m["prompt_tokens_per_sec"] = .num(rounded(value, 1)) }
                hasData = true
            case "llamacpp:predicted_tokens_seconds":
                if value > 0 { m["tokens_per_sec"] = .num(rounded(value, 1)) }
                hasData = true
            case "llamacpp:requests_processing":
                m["inference_active"] = .bool(value > 0)
                m["in_flight_requests"] = .num(value)
                hasData = true
            default:
                break
            }
        }
        if hasData {
            m["source"] = .str("llama-server-metrics")
        }
        return m
    }

    /// Parses one Prometheus exposition line: `metric_name[{labels}] value [timestamp]`.
    static func extractPrometheusMetric(from line: String) -> (name: String, value: Double)? {
        guard let nameEnd = line.firstIndex(where: { $0 == "{" || $0 == " " || $0 == "\t" }) else {
            return nil
        }
        let metricName = String(line[..<nameEnd])
        guard !metricName.isEmpty else { return nil }

        let remainder: Substring
        if line[nameEnd] == "{" {
            // Find the closing brace (respecting quoted label values).
            var idx = line.index(after: nameEnd)
            var inQuotes = false
            var escape = false
            var closeBrace: String.Index?
            while idx < line.endIndex {
                let c = line[idx]
                if escape {
                    escape = false
                } else if c == "\\" && inQuotes {
                    escape = true
                } else if c == "\"" {
                    inQuotes.toggle()
                } else if c == "}" && !inQuotes {
                    closeBrace = idx
                    break
                }
                idx = line.index(after: idx)
            }
            guard let endBrace = closeBrace else { return nil }
            remainder = line[line.index(after: endBrace)...]
        } else {
            remainder = line[nameEnd...]
        }

        let valueTokens = remainder.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let valueToken = valueTokens.first,
              let value = Double(valueToken),
              value.isFinite else {
            return nil
        }
        return (metricName, value)
    }
}
