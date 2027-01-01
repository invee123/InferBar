import Foundation

// MARK: - OMLXAuth

/// Resolves the oMLX admin/API Bearer token without ever logging or printing it.
///
/// Priority (matching `omlx/settings.py:55,1447` and `omlx/cli.py:665`):
/// 1. `OMLX_API_KEY` environment variable (any URL).
/// 2. Loopback-only auto-read of `auth.api_key` from `<base_path>/settings.json`,
///    where `<base_path>` resolves `OMLX_BASE_PATH` →
///    `~/Library/Application Support/oMLX/base-path` → `~/.omlx`.
final class OMLXAuth {

    static let shared = OMLXAuth()

    private let lock = NSLock()
    private let environment: () -> [String: String]
    private let bootstrapFileURL: URL
    private let defaultBaseDir: URL

    private var cachedSettingsPath: String?
    private var cachedModDate: Date?
    private var cachedFileKey: String?

    init(
        environment: @escaping () -> [String: String] = { ProcessInfo.processInfo.environment },
        bootstrapFileURL: URL? = nil,
        defaultBaseDir: URL? = nil
    ) {
        self.environment = environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.bootstrapFileURL = bootstrapFileURL
            ?? home
                .appendingPathComponent("Library/Application Support/oMLX/base-path")
        self.defaultBaseDir = defaultBaseDir
            ?? home.appendingPathComponent(".omlx")
    }

    /// Returns `Authorization: Bearer …` headers when an API key applies to `targetURL`.
    func headers(for targetURL: String) -> [String: String] {
        guard let key = resolveAPIKey(for: targetURL), !key.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(key)"]
    }

    /// Re-reads `settings.json` (e.g. after a 401 on key rotation).
    /// Returns `true` if the resolved file key for `targetURL` changed.
    func reloadIfChanged(for targetURL: String) -> Bool {
        let env = environment()
        if let envKey = env["OMLX_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return false
        }
        lock.lock()
        let before = cachedFileKey
        cachedModDate = nil
        cachedSettingsPath = nil
        cachedFileKey = nil
        lock.unlock()
        let after = resolveAPIKey(for: targetURL)
        return before != after
    }

    func resolveAPIKey(for targetURL: String) -> String? {
        let env = environment()
        if let envKey = env["OMLX_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return envKey
        }

        // Never transmit a local settings.json secret to a non-loopback host.
        guard LLMServerProbe.isLoopbackURL(targetURL) else { return nil }

        let settingsURL = resolvedBaseDirectory(env: env).appendingPathComponent("settings.json")
        let path = settingsURL.path

        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let modDate = attrs?[.modificationDate] as? Date

        lock.lock()
        if cachedSettingsPath == path, cachedModDate == modDate, modDate != nil {
            let key = cachedFileKey
            lock.unlock()
            return key
        }
        lock.unlock()

        let loaded = Self.readAPIKeyFromSettingsFile(settingsURL)

        lock.lock()
        cachedSettingsPath = path
        cachedModDate = modDate
        cachedFileKey = loaded
        lock.unlock()
        return loaded
    }

    func resolvedBaseDirectory(env: [String: String]? = nil) -> URL {
        let activeEnv = env ?? environment()
        if let raw = activeEnv["OMLX_BASE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath)
        }
        if let data = try? Data(contentsOf: bootstrapFileURL),
           let raw = String(data: data, encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath)
        }
        return defaultBaseDir
    }

    static func readAPIKeyFromSettingsFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = root["auth"] as? [String: Any],
              let raw = auth["api_key"] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - OMLXStateStore

/// Holds live/recent oMLX performance metrics, lazy alias metadata from
/// `/v1/models/status`, and an atomic on-disk cache (`omlx_stats.json`)
/// for relaunches and one-shot CLI snapshots.
final class OMLXStateStore {

    static let shared = OMLXStateStore()

    struct ModelMetadata: Equatable {
        let id: String
        let modelAlias: String?
        let additionalAliases: [String]
        let modelType: String?
        let actualSize: Double?
        let estimatedSize: Double?
        let isLoading: Bool
        let loaded: Bool

        var displayName: String {
            if let alias = modelAlias, !alias.isEmpty { return alias }
            return id
        }
    }

    struct SessionStats: Equatable {
        let totalRequests: Int
        let avgPrefillTPS: Double?
        let avgGenerationTPS: Double?
        let totalPromptTokens: Int?
        let totalCompletionTokens: Int?
        let totalCachedTokens: Int?
        let cacheEfficiency: Double?
        let uptimeSeconds: Double?
    }

    struct ActivityModel: Equatable {
        let id: String
        let isLoading: Bool
        let loadingElapsedSeconds: Double?
        let loadingRemainingSeconds: Double?
        let actualSize: Double?
        let estimatedSize: Double?
        let pinned: Bool
        let activeRequests: Int
        let waitingRequests: Int
        let idleSeconds: Double?
        let ttlRemainingSeconds: Double?
        let prefillingRequestIDs: [String]
        let prefillSpeedTPS: Double?
        let generatingRequestIDs: [String]
        let generateSpeedTPS: Double?
        let generatedTokens: Int?
        let promptTokens: Int?
        let hasActivities: Bool
    }

    struct ActivityPayload: Equatable {
        let models: [ActivityModel]
        let modelMemoryUsed: Double?
        let modelMemoryMax: Double?
        let memoryPressureEnabled: Bool
        let memoryPressureLevel: String?
        let totalActiveRequests: Int
        let totalWaitingRequests: Int
    }

    private struct PerfState {
        var upstreamURL: String?
        var activeModelID: String?
        var inferenceActive = false
        var tokensPerSec: Double?
        var promptTokensPerSec: Double?
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var cacheEfficiency: Double?
        var lastRequestAt: Date?
        var source: String = "omlx-activity"

        // Turn tracking
        var activeRequestIDs: Set<String> = []
        var observedLiveTurnForModel = false
        var pendingLiveTurns = 0
        var lastSessionRequests: Int?
        var lastSessionUptime: Double?
        var lastStatsFetchAt: Date?

        func toCacheDictionary() -> [String: Any] {
            var d: [String: Any] = [:]
            if let activeModelID { d["active_model_id"] = activeModelID }
            d["inference_active"] = inferenceActive
            if let tokensPerSec { d["tokens_per_sec"] = tokensPerSec }
            if let promptTokensPerSec { d["prompt_tokens_per_sec"] = promptTokensPerSec }
            if let promptTokens { d["prompt_tokens"] = Double(promptTokens) }
            if let completionTokens { d["completion_tokens"] = Double(completionTokens) }
            if let cachedTokens { d["cached_tokens"] = Double(cachedTokens) }
            if let cacheEfficiency { d["cache_efficiency"] = cacheEfficiency }
            if let lastRequestAt { d["last_request_at"] = OMLXStateStore.iso8601(from: lastRequestAt) }
            d["source"] = source
            return d
        }

        mutating func clearRates() {
            tokensPerSec = nil
            promptTokensPerSec = nil
            promptTokens = nil
            completionTokens = nil
            cachedTokens = nil
            cacheEfficiency = nil
            observedLiveTurnForModel = false
        }
    }

    private struct MetadataCache {
        let baseURL: String
        let fetchedAt: Date
        let byID: [String: ModelMetadata]
    }

    private let lock = NSRecursiveLock()
    private let rateDisplayTTL: TimeInterval
    private let metadataTTL: TimeInterval
    private let statsRefreshInterval: TimeInterval
    private let adminCooldownInterval: TimeInterval
    private let cacheDirectory: URL

    private var state = PerfState()
    private var hydrated = false
    private var metadataCache: MetadataCache?
    private var adminBlockedUntil: [String: Date] = [:]

    init(
        rateDisplayTTL: TimeInterval? = nil,
        metadataTTL: TimeInterval = 60.0,
        statsRefreshInterval: TimeInterval = 10.0,
        adminCooldownInterval: TimeInterval = 30.0,
        cacheDirectory: URL? = nil
    ) {
        let env = ProcessInfo.processInfo.environment
        self.rateDisplayTTL = rateDisplayTTL
            ?? Double(env["OMLX_RATE_DISPLAY_TTL_SEC"] ?? "1800") ?? 1800
        self.metadataTTL = metadataTTL
        self.statsRefreshInterval = statsRefreshInterval
        self.adminCooldownInterval = adminCooldownInterval
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDir
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        state.inferenceActive = false
        state.activeRequestIDs.removeAll()
        if state.lastRequestAt != nil {
            writeCacheLocked()
        }
    }

    func resetForTesting() {
        lock.lock(); defer { lock.unlock() }
        state = PerfState()
        hydrated = false
        metadataCache = nil
        adminBlockedUntil.removeAll()
    }

    // MARK: - Admin 401 cooldown

    func isAdminInCooldown(baseURL: String, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let until = adminBlockedUntil[baseURL] else { return false }
        if now >= until {
            adminBlockedUntil.removeValue(forKey: baseURL)
            return false
        }
        return true
    }

    func markAdminUnauthorized(baseURL: String, now: Date) {
        lock.lock(); defer { lock.unlock() }
        adminBlockedUntil[baseURL] = now.addingTimeInterval(adminCooldownInterval)
    }

    func clearAdminCooldown(baseURL: String) {
        lock.lock(); defer { lock.unlock() }
        adminBlockedUntil.removeValue(forKey: baseURL)
    }

    // MARK: - Metadata / Alias Cache

    func cachedMetadata(
        for baseURL: String,
        requiredModelIDs: [String],
        now: Date
    ) -> [String: ModelMetadata]? {
        lock.lock(); defer { lock.unlock() }
        guard let cache = metadataCache,
              cache.baseURL == baseURL,
              now.timeIntervalSince(cache.fetchedAt) < metadataTTL else {
            return nil
        }
        for id in requiredModelIDs where cache.byID[id] == nil {
            return nil
        }
        return cache.byID
    }

    func storeMetadata(_ byID: [String: ModelMetadata], for baseURL: String, now: Date) {
        lock.lock(); defer { lock.unlock() }
        metadataCache = MetadataCache(baseURL: baseURL, fetchedAt: now, byID: byID)
    }

    // MARK: - Live & Session Rate State Machine

    /// Updates state from a live `/admin/api/activity` poll for `primaryModel` and
    /// returns whether the caller should fetch `/admin/api/stats?model=<id>&scope=session`
    /// to backfill missing speeds or detect turns completed while the popover was closed.
    func updateFromActivity(
        baseURL: String,
        primary: ActivityModel,
        now: Date
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        hydrateIfNeededLocked(now: now)

        let upstreamChanged = state.upstreamURL != nil && state.upstreamURL != baseURL
        let modelChanged = state.activeModelID != nil && state.activeModelID != primary.id
        if upstreamChanged || modelChanged {
            state.clearRates()
            state.activeRequestIDs.removeAll()
            state.pendingLiveTurns = 0
            state.lastSessionRequests = nil
            state.lastSessionUptime = nil
            state.lastStatsFetchAt = nil
            state.lastRequestAt = nil
        }
        state.upstreamURL = baseURL
        state.activeModelID = primary.id

        let isActive = primary.activeRequests > 0
            || !primary.prefillingRequestIDs.isEmpty
            || !primary.generatingRequestIDs.isEmpty
            || primary.hasActivities

        if isActive {
            let currentIDs = Set(primary.prefillingRequestIDs + primary.generatingRequestIDs)
            let wasIdle = !state.inferenceActive
            let startedNewRequests = !currentIDs.isEmpty && currentIDs.isDisjoint(with: state.activeRequestIDs)
            if wasIdle || startedNewRequests {
                state.clearRates()
            }
            state.activeRequestIDs = currentIDs
            state.inferenceActive = true
            state.lastRequestAt = now

            if let pp = primary.prefillSpeedTPS, pp > 0 {
                state.promptTokensPerSec = pp
                state.observedLiveTurnForModel = true
                state.source = "omlx-activity"
            }
            if let gen = primary.generateSpeedTPS, gen > 0 {
                state.tokensPerSec = gen
                state.observedLiveTurnForModel = true
                state.source = "omlx-activity"
            }
            if let pt = primary.promptTokens, pt > 0 { state.promptTokens = pt }
            if let ct = primary.generatedTokens, ct > 0 { state.completionTokens = ct }

            writeCacheLocked()
            return false
        }

        // Idle or loading
        let justFinished = state.inferenceActive
        state.inferenceActive = false
        state.activeRequestIDs.removeAll()

        if let idle = primary.idleSeconds, idle >= 0 {
            let derivedAt = now.addingTimeInterval(-idle)
            if state.lastRequestAt == nil || !state.observedLiveTurnForModel {
                state.lastRequestAt = derivedAt
            }
        }

        if justFinished {
            state.pendingLiveTurns += 1
            state.lastRequestAt = now
            writeCacheLocked()
        }

        guard !primary.isLoading else { return false }

        // Need session stats?
        // 1. Missing either rate side (initial sample, relaunch, CLI one-shot, or
        //    sub-second prefill missed between 1 Hz ticks).
        if state.tokensPerSec == nil || state.promptTokensPerSec == nil {
            if let lastFetch = state.lastStatsFetchAt,
               !justFinished,
               now.timeIntervalSince(lastFetch) < statsRefreshInterval {
                return false
            }
            return true
        }
        // 2. Just transitioned active -> idle: refresh session request baseline once.
        if justFinished {
            return true
        }
        // 3. Periodic low-frequency idle check (every ~10s) to catch requests
        //    that completed while the popover was closed.
        if let lastFetch = state.lastStatsFetchAt {
            return now.timeIntervalSince(lastFetch) >= statsRefreshInterval
        }
        return true
    }

    /// Merges per-model session stats returned by `/admin/api/stats?model=<id>&scope=session`.
    func applySessionStats(
        _ stats: SessionStats,
        forModel modelID: String,
        idleSeconds: Double?,
        now: Date
    ) {
        lock.lock(); defer { lock.unlock() }
        guard state.activeModelID == modelID else { return }
        state.lastStatsFetchAt = now

        let prevCount = state.lastSessionRequests
        let prevUptime = state.lastSessionUptime
        let serverRestarted = (prevUptime != nil && stats.uptimeSeconds != nil && stats.uptimeSeconds! + 1 < prevUptime!)
            || (prevCount != nil && stats.totalRequests < prevCount!)

        if serverRestarted {
            state.clearRates()
        }

        let unobservedRequestsCompleted: Bool
        if let prev = prevCount, !serverRestarted {
            unobservedRequestsCompleted = stats.totalRequests > prev + state.pendingLiveTurns
        } else {
            unobservedRequestsCompleted = !state.observedLiveTurnForModel
        }

        state.pendingLiveTurns = 0
        state.lastSessionRequests = stats.totalRequests
        state.lastSessionUptime = stats.uptimeSeconds

        guard stats.totalRequests > 0 else { return }

        if let idle = idleSeconds, idle >= 0 {
            let derived = now.addingTimeInterval(-idle)
            if state.lastRequestAt == nil || unobservedRequestsCompleted {
                state.lastRequestAt = derived
            }
        } else if state.lastRequestAt == nil {
            state.lastRequestAt = now
        }

        if unobservedRequestsCompleted || !state.observedLiveTurnForModel {
            if let gen = stats.avgGenerationTPS, gen > 0 {
                state.tokensPerSec = gen
            }
            if let pp = stats.avgPrefillTPS, pp > 0 {
                state.promptTokensPerSec = pp
            }
            state.observedLiveTurnForModel = false
            state.source = "omlx-stats-avg"
        } else {
            // Keep live-observed side(s), backfill whichever side wasn't caught live.
            if state.tokensPerSec == nil, let gen = stats.avgGenerationTPS, gen > 0 {
                state.tokensPerSec = gen
            }
            if state.promptTokensPerSec == nil, let pp = stats.avgPrefillTPS, pp > 0 {
                state.promptTokensPerSec = pp
            }
        }

        if let pt = stats.totalPromptTokens, state.promptTokens == nil { state.promptTokens = pt }
        if let ct = stats.totalCompletionTokens, state.completionTokens == nil { state.completionTokens = ct }
        if let cached = stats.totalCachedTokens { state.cachedTokens = cached }
        if let eff = stats.cacheEfficiency { state.cacheEfficiency = eff }

        writeCacheLocked()
    }

    /// Returns rate metrics for `modelID` if fresh within `rateDisplayTTL` (or actively running).
    func rateMetrics(forModel modelID: String, now: Date) -> Metrics {
        lock.lock(); defer { lock.unlock() }
        hydrateIfNeededLocked(now: now)

        guard state.activeModelID == modelID else { return [:] }

        if let last = state.lastRequestAt, !state.inferenceActive {
            if now.timeIntervalSince(last) > rateDisplayTTL {
                return [:]
            }
        }

        var m: Metrics = [:]
        if let tps = state.tokensPerSec, tps > 0 {
            m["tokens_per_sec"] = .num(rounded(tps, 1))
        }
        if let ptps = state.promptTokensPerSec, ptps > 0 {
            m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1))
        }
        if let pt = state.promptTokens, pt > 0 {
            m["prompt_tokens"] = .num(Double(pt))
        }
        if let ct = state.completionTokens, ct > 0 {
            m["completion_tokens"] = .num(Double(ct))
        }
        if let cached = state.cachedTokens, cached > 0 {
            m["cached_tokens"] = .num(Double(cached))
        }
        if let eff = state.cacheEfficiency, eff > 0 {
            m["cache_efficiency"] = .num(rounded(eff, 1))
        }
        if let last = state.lastRequestAt {
            m["last_request_at"] = .str(Self.iso8601(from: last))
        }
        if m["tokens_per_sec"] != nil || m["prompt_tokens_per_sec"] != nil {
            m["source"] = .str(state.source)
        }
        return m
    }

    // MARK: - Atomic disk cache

    private static var defaultCacheDir: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("InferBar")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var cacheFileURL: URL {
        cacheDirectory.appendingPathComponent("omlx_stats.json")
    }

    static func iso8601(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func parseISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    private func hydrateIfNeededLocked(now: Date) {
        guard !hydrated else { return }
        hydrated = true
        guard let data = try? Data(contentsOf: cacheFileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let ts = obj["last_request_at"] as? String, let date = Self.parseISO8601(ts) {
            if now.timeIntervalSince(date) > rateDisplayTTL { return }
            state.lastRequestAt = date
        }
        if let id = obj["active_model_id"] as? String { state.activeModelID = id }
        if let tps = obj["tokens_per_sec"] as? Double { state.tokensPerSec = tps }
        if let ptps = obj["prompt_tokens_per_sec"] as? Double { state.promptTokensPerSec = ptps }
        if let pt = obj["prompt_tokens"] as? Double { state.promptTokens = Int(pt) }
        if let ct = obj["completion_tokens"] as? Double { state.completionTokens = Int(ct) }
        if let cached = obj["cached_tokens"] as? Double { state.cachedTokens = Int(cached) }
        if let eff = obj["cache_efficiency"] as? Double { state.cacheEfficiency = eff }
        if let src = obj["source"] as? String { state.source = src }
        state.inferenceActive = false
    }

    private func writeCacheLocked() {
        guard let data = try? JSONSerialization.data(withJSONObject: state.toCacheDictionary(), options: []) else {
            return
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let url = cacheFileURL
        let tmpURL = URL(fileURLWithPath: url.path + ".tmp", isDirectory: false)
        _ = try? data.write(to: tmpURL)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmpURL)
    }

    static func readCache(from url: URL, ttl: TimeInterval = 1800, now: Date = Date()) -> Metrics? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let ts = obj["last_request_at"] as? String,
           let date = parseISO8601(ts),
           now.timeIntervalSince(date) > ttl {
            return nil
        }
        var m: Metrics = [:]
        if let id = obj["active_model_id"] as? String { m["active_model_id"] = .str(id) }
        if let active = obj["inference_active"] as? Bool { m["inference_active"] = .bool(active) }
        if let tps = obj["tokens_per_sec"] as? Double { m["tokens_per_sec"] = .num(rounded(tps, 1)) }
        if let ptps = obj["prompt_tokens_per_sec"] as? Double { m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1)) }
        if let lra = obj["last_request_at"] as? String { m["last_request_at"] = .str(lra) }
        if let src = obj["source"] as? String { m["source"] = .str(src) }
        return m.isEmpty ? nil : m
    }
}

// MARK: - OMLXCollector

/// oMLX 0.8.9 collector supporting both:
/// - **llama-swap front door** (`GET http://127.0.0.1:8080/running`): finds the dynamic
///   oMLX upstream port from `proxy` / `cmd` (or `omlx-server` process fallback),
///   confirms it via `GET <upstream>/health`, and reads `/admin/api/activity`,
///   lazy `/v1/models/status`, and on-demand `/admin/api/stats`.
/// - **Direct oMLX** (`OMLX_URL` env override, or direct oMLX listening on `:8080`).
public final class OMLXCollector: Collector {
    public let name = "omlx"
    public let interval: TimeInterval = 1.0

    private let probe: LLMServerProbe
    private let auth: OMLXAuth
    private let store: OMLXStateStore
    private let httpGet: SyncHTTPGet
    private let environment: () -> [String: String]
    private let now: () -> Date

    public convenience init() {
        self.init(
            probe: .shared,
            auth: .shared,
            store: .shared,
            httpGet: defaultSyncHTTPGet,
            environment: { ProcessInfo.processInfo.environment },
            now: Date.init
        )
    }

    init(
        probe: LLMServerProbe,
        auth: OMLXAuth,
        store: OMLXStateStore,
        httpGet: @escaping SyncHTTPGet,
        environment: @escaping () -> [String: String] = { ProcessInfo.processInfo.environment },
        now: @escaping () -> Date = Date.init
    ) {
        self.probe = probe
        self.auth = auth
        self.store = store
        self.httpGet = httpGet
        self.environment = environment
        self.now = now
    }

    public func sample() -> Metrics? {
        let env = environment()

        // 1. Explicit OMLX_URL override → sample directly.
        if let rawExplicit = env["OMLX_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawExplicit.isEmpty {
            let explicit = LLMServerProbe.normalizeBaseURL(rawExplicit)
            guard probe.isOMLXHealthEndpoint(baseURL: explicit) else { return nil }
            return sampleOMLXUpstream(baseURL: explicit, frontDoorEntry: nil)
        }

        // 2. Primary path: check llama-swap front door on LLAMACPP_URL (default :8080).
        let frontDoor = LLMServerProbe.normalizeBaseURL(
            env["LLAMACPP_URL"] ?? "http://127.0.0.1:8080"
        )
        let runningResult = probe.fetchLlamaSwapRunning(baseURL: frontDoor)

        switch runningResult.outcome {
        case .running(let entries):
            for entry in entries {
                let contextKey = "\(entry.model)|\(entry.cmd ?? "")"
                for candidate in probe.candidateUpstreamURLs(for: entry) {
                    if probe.isOMLXHealthEndpoint(baseURL: candidate, contextKey: contextKey) {
                        return sampleOMLXUpstream(baseURL: candidate, frontDoorEntry: entry)
                    }
                }
                if entry.state == "starting", LLMServerProbe.looksLikeOMLXCommand(entry.cmd) {
                    return buildStartingFallback(for: entry)
                }
            }
            // llama-swap is up, but either idle (no model loaded) or serving llama.cpp.
            return nil

        case .notFound:
            // No llama-swap on frontDoor; check if oMLX is directly on frontDoor.
            if probe.detect(baseURL: frontDoor) == .omlx {
                return sampleOMLXUpstream(baseURL: frontDoor, frontDoorEntry: nil)
            }
            return sampleDiscoveredProcessFallback()

        case .unavailable:
            return sampleDiscoveredProcessFallback()
        }
    }

    private func sampleDiscoveredProcessFallback() -> Metrics? {
        for candidate in probe.discoveredOMLXProcessURLs() {
            if probe.isOMLXHealthEndpoint(baseURL: candidate) {
                return sampleOMLXUpstream(baseURL: candidate, frontDoorEntry: nil)
            }
        }
        return nil
    }

    private func buildStartingFallback(for entry: LlamaSwapRunningEntry) -> Metrics {
        [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx"),
            "loading_models": .arr([.str(entry.model)]),
            "active_model_id": .str(entry.model),
            "display_name": .str(entry.model),
            "inference_active": .bool(false),
            "inference_phase": .str("loading"),
            "in_flight_requests": .num(0),
            "source": .str("llama-swap-omlx-starting")
        ]
    }

    // MARK: - Upstream sampling

    private func sampleOMLXUpstream(
        baseURL: String,
        frontDoorEntry: LlamaSwapRunningEntry?
    ) -> Metrics? {
        let sampleTime = now()
        var headers = auth.headers(for: baseURL)

        // Primary 1 Hz lightweight live endpoint: GET /admin/api/activity
        if !store.isAdminInCooldown(baseURL: baseURL, now: sampleTime) {
            var actResp = httpGet(baseURL + "/admin/api/activity", headers, 1.5)
            if actResp?.statusCode == 401, auth.reloadIfChanged(for: baseURL) {
                headers = auth.headers(for: baseURL)
                actResp = httpGet(baseURL + "/admin/api/activity", headers, 1.5)
            }

            if let resp = actResp {
                if resp.statusCode == 200, let payload = Self.parseActivityPayload(resp.data) {
                    store.clearAdminCooldown(baseURL: baseURL)
                    return buildMetricsFromActivity(
                        payload,
                        baseURL: baseURL,
                        headers: headers,
                        frontDoorEntry: frontDoorEntry,
                        now: sampleTime
                    )
                } else if resp.statusCode == 401 {
                    store.markAdminUnauthorized(baseURL: baseURL, now: sampleTime)
                } else {
                    probe.invalidate(baseURL: baseURL)
                    return nil
                }
            } else {
                probe.invalidate(baseURL: baseURL)
                return nil
            }
        }

        // Fallback when /admin/api/activity returned 401: GET /api/status + /v1/models/status
        if let statusResp = httpGet(baseURL + "/api/status", headers, 1.5),
           statusResp.statusCode == 200,
           let statusRoot = try? JSONSerialization.jsonObject(with: statusResp.data) as? [String: Any] {
            return buildMetricsFromStatus(
                statusRoot,
                baseURL: baseURL,
                headers: headers,
                frontDoorEntry: frontDoorEntry,
                now: sampleTime
            )
        }

        // Last resort (e.g. auth enabled without readable key): unauthenticated /health
        if let healthResp = httpGet(baseURL + "/health", [:], 1.0),
           LLMServerProbe.isOMLXHealthResponse(healthResp),
           let root = try? JSONSerialization.jsonObject(with: healthResp.data) as? [String: Any] {
            return buildMetricsFromHealth(root, frontDoorEntry: frontDoorEntry)
        }

        probe.invalidate(baseURL: baseURL)
        return nil
    }

    private func fetchMetadataIfNeeded(
        baseURL: String,
        headers: [String: String],
        requiredModelIDs: [String],
        now: Date
    ) -> [String: OMLXStateStore.ModelMetadata] {
        if let cached = store.cachedMetadata(for: baseURL, requiredModelIDs: requiredModelIDs, now: now) {
            return cached
        }
        guard let resp = httpGet(baseURL + "/v1/models/status", headers, 1.5),
              resp.statusCode == 200,
              let parsed = Self.parseModelsStatus(resp.data) else {
            return [:]
        }
        store.storeMetadata(parsed, for: baseURL, now: now)
        return parsed
    }

    private func buildMetricsFromActivity(
        _ payload: OMLXStateStore.ActivityPayload,
        baseURL: String,
        headers: [String: String],
        frontDoorEntry: LlamaSwapRunningEntry?,
        now: Date
    ) -> Metrics {
        var m: Metrics = [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx")
        ]

        let modelIDs = payload.models.map(\.id)
        let requiredIDs = frontDoorEntry.map { modelIDs.contains($0.model) ? modelIDs : modelIDs + [$0.model] } ?? modelIDs
        let metadata = requiredIDs.isEmpty
            ? [:]
            : fetchMetadataIfNeeded(baseURL: baseURL, headers: headers, requiredModelIDs: requiredIDs, now: now)

        if let used = payload.modelMemoryUsed, used > 0 {
            m["memory_used_bytes"] = .num(used)
        }
        if let maxMem = payload.modelMemoryMax, maxMem > 0 {
            m["memory_max_bytes"] = .num(maxMem)
        }
        if payload.memoryPressureEnabled, let level = payload.memoryPressureLevel, !level.isEmpty {
            m["memory_pressure"] = .str(level)
        }
        m["in_flight_requests"] = .num(Double(payload.totalActiveRequests))
        if payload.totalWaitingRequests > 0 {
            m["waiting_requests"] = .num(Double(payload.totalWaitingRequests))
        }

        // Handoff: llama-swap reports a model starting/ready on this oMLX upstream,
        // before oMLX's engine_pool has populated active_models.models.
        if payload.models.isEmpty {
            if let entry = frontDoorEntry {
                let displayName = metadata[entry.model]?.displayName ?? entry.model
                m["loading_models"] = .arr([.str(entry.model)])
                m["active_model_id"] = .str(entry.model)
                m["display_name"] = .str(displayName)
                m["inference_active"] = .bool(false)
                m["inference_phase"] = .str("loading")
                if let est = metadata[entry.model]?.estimatedSize, est > 0 {
                    m["model_memory_bytes"] = .num(est)
                }
                m["source"] = .str("omlx-activity")
                return m
            }
            m["inference_active"] = .bool(false)
            m["inference_phase"] = .str("idle")
            m["source"] = .str("omlx-activity")
            return m
        }

        let primary = Self.selectPrimaryModel(
            from: payload.models,
            metadata: metadata,
            preferredModelID: frontDoorEntry?.model
        )

        let loadedModels = payload.models.filter { !$0.isLoading }
        let loadingModels = payload.models.filter { $0.isLoading }

        if !loadedModels.isEmpty {
            // Put primary first so consumers reading loaded_model_ids[0] match active_model_id.
            var ordered = loadedModels.map(\.id)
            if let idx = ordered.firstIndex(of: primary.id), idx > 0 {
                ordered.remove(at: idx)
                ordered.insert(primary.id, at: 0)
            }
            m["loaded_models"] = .arr(ordered.map { .str($0) })
            m["loaded_model_ids"] = .arr(ordered.map { .str($0) })
        }
        if !loadingModels.isEmpty {
            var ordered = loadingModels.map(\.id)
            if let idx = ordered.firstIndex(of: primary.id), idx > 0 {
                ordered.remove(at: idx)
                ordered.insert(primary.id, at: 0)
            }
            m["loading_models"] = .arr(ordered.map { .str($0) })
        }

        m["active_model_id"] = .str(primary.id)
        let displayName = metadata[primary.id]?.displayName ?? primary.id
        m["display_name"] = .str(displayName)

        if let actual = primary.actualSize, actual > 0 {
            m["model_memory_bytes"] = .num(actual)
            if m["memory_used_bytes"] == nil {
                m["memory_used_bytes"] = .num(actual)
            }
        } else if let est = primary.estimatedSize, est > 0 {
            m["model_memory_bytes"] = .num(est)
        }

        let isActive = primary.activeRequests > 0
            || !primary.prefillingRequestIDs.isEmpty
            || !primary.generatingRequestIDs.isEmpty
            || primary.hasActivities
        m["inference_active"] = .bool(isActive)

        let phase: String
        if primary.isLoading {
            phase = "loading"
        } else if !primary.generatingRequestIDs.isEmpty {
            phase = "generating"
        } else if !primary.prefillingRequestIDs.isEmpty {
            phase = "prefilling"
        } else if isActive {
            phase = "generating"
        } else {
            phase = "idle"
        }
        m["inference_phase"] = .str(phase)

        if !isActive, !primary.isLoading {
            if let idle = primary.idleSeconds { m["idle_seconds"] = .num(rounded(idle, 1)) }
            if let ttl = primary.ttlRemainingSeconds { m["ttl_remaining_seconds"] = .num(rounded(ttl, 1)) }
        }

        let needsStats = store.updateFromActivity(baseURL: baseURL, primary: primary, now: now)
        if needsStats, let stats = fetchSessionStats(baseURL: baseURL, modelID: primary.id, headers: headers) {
            store.applySessionStats(stats, forModel: primary.id, idleSeconds: primary.idleSeconds, now: now)
        }

        let rates = store.rateMetrics(forModel: primary.id, now: now)
        m.merge(rates) { _, new in new }
        if m["source"] == nil {
            m["source"] = .str("omlx-activity")
        }
        return m
    }

    private func fetchSessionStats(
        baseURL: String,
        modelID: String,
        headers: [String: String]
    ) -> OMLXStateStore.SessionStats? {
        var components = URLComponents(string: baseURL + "/admin/api/stats")
        components?.queryItems = [
            URLQueryItem(name: "model", value: modelID),
            URLQueryItem(name: "scope", value: "session")
        ]
        guard let urlString = components?.url?.absoluteString,
              let resp = httpGet(urlString, headers, 1.5),
              resp.statusCode == 200 else {
            return nil
        }
        return Self.parseSessionStats(resp.data)
    }

    private func buildMetricsFromStatus(
        _ root: [String: Any],
        baseURL: String,
        headers: [String: String],
        frontDoorEntry: LlamaSwapRunningEntry?,
        now: Date
    ) -> Metrics {
        var m: Metrics = [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx"),
            "source": .str("omlx-status")
        ]

        let loaded = (root["loaded_models"] as? [String] ?? []).filter { !$0.isEmpty }
        let activeReqs = Self.intValue(root["active_requests"]) ?? 0
        let waitingReqs = Self.intValue(root["waiting_requests"]) ?? 0
        let loadingCount = Self.intValue(root["models_loading"]) ?? 0
        let totalReqs = Self.intValue(root["total_requests"]) ?? 0

        let metadata = fetchMetadataIfNeeded(
            baseURL: baseURL,
            headers: headers,
            requiredModelIDs: loaded,
            now: now
        )
        let loadingIDs = metadata.values.filter(\.isLoading).map(\.id).sorted()

        if !loaded.isEmpty {
            m["loaded_models"] = .arr(loaded.map { .str($0) })
            m["loaded_model_ids"] = .arr(loaded.map { .str($0) })
        }
        if !loadingIDs.isEmpty {
            m["loading_models"] = .arr(loadingIDs.map { .str($0) })
        } else if loadingCount > 0, let entry = frontDoorEntry {
            m["loading_models"] = .arr([.str(entry.model)])
        }

        let primaryID = frontDoorEntry.flatMap { loaded.contains($0.model) ? $0.model : nil }
            ?? loaded.first
            ?? loadingIDs.first
            ?? frontDoorEntry?.model
        if let primaryID {
            m["active_model_id"] = .str(primaryID)
            m["display_name"] = .str(metadata[primaryID]?.displayName ?? primaryID)
            if let actual = metadata[primaryID]?.actualSize, actual > 0 {
                m["model_memory_bytes"] = .num(actual)
            } else if let est = metadata[primaryID]?.estimatedSize, est > 0 {
                m["model_memory_bytes"] = .num(est)
            }
        }

        if let used = Self.doubleValue(root["model_memory_used"]), used > 0 {
            m["memory_used_bytes"] = .num(used)
        }
        if let maxMem = Self.doubleValue(root["model_memory_max"]), maxMem > 0 {
            m["memory_max_bytes"] = .num(maxMem)
        }

        let isActive = activeReqs > 0
        m["inference_active"] = .bool(isActive)
        m["in_flight_requests"] = .num(Double(activeReqs))
        if waitingReqs > 0 { m["waiting_requests"] = .num(Double(waitingReqs)) }

        let phase: String
        if isActive {
            phase = "generating"
        } else if loadingCount > 0 || !loadingIDs.isEmpty {
            phase = "loading"
        } else {
            phase = "idle"
        }
        m["inference_phase"] = .str(phase)

        if totalReqs > 0 {
            if let tps = Self.doubleValue(root["avg_generation_tps"]), tps > 0 {
                m["tokens_per_sec"] = .num(rounded(tps, 1))
            }
            if let ptps = Self.doubleValue(root["avg_prefill_tps"]), ptps > 0 {
                m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1))
            }
            if let pt = Self.intValue(root["total_prompt_tokens"]), pt > 0 {
                m["prompt_tokens"] = .num(Double(pt))
            }
            if let ct = Self.intValue(root["total_completion_tokens"]), ct > 0 {
                m["completion_tokens"] = .num(Double(ct))
            }
            if let cached = Self.intValue(root["total_cached_tokens"]), cached > 0 {
                m["cached_tokens"] = .num(Double(cached))
            }
            if let eff = Self.doubleValue(root["cache_efficiency"]), eff > 0 {
                m["cache_efficiency"] = .num(rounded(eff, 1))
            }
        }

        return m
    }

    private func buildMetricsFromHealth(
        _ root: [String: Any],
        frontDoorEntry: LlamaSwapRunningEntry?
    ) -> Metrics {
        var m: Metrics = [
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx"),
            "auth_required": .bool(true),
            "inference_active": .bool(false),
            "source": .str("omlx-health")
        ]

        let status = root["status"] as? String
        if let pool = root["engine_pool"] as? [String: Any] {
            if let mem = Self.doubleValue(pool["current_model_memory"]), mem > 0 {
                m["memory_used_bytes"] = .num(mem)
            }
            if let ceiling = Self.doubleValue(pool["final_ceiling"]), ceiling > 0 {
                m["memory_max_bytes"] = .num(ceiling)
            }
        }
        if let entry = frontDoorEntry {
            m["active_model_id"] = .str(entry.model)
            m["display_name"] = .str(entry.model)
            if status == "loading" || entry.state == "starting" {
                m["loading_models"] = .arr([.str(entry.model)])
                m["inference_phase"] = .str("loading")
            } else {
                m["loaded_models"] = .arr([.str(entry.model)])
                m["loaded_model_ids"] = .arr([.str(entry.model)])
                m["inference_phase"] = .str("idle")
            }
        } else {
            m["inference_phase"] = .str(status == "loading" ? "loading" : "idle")
        }
        return m
    }

    // MARK: - Pure Parsers (internal for unit tests)

    static func parseActivityPayload(_ data: Data) -> OMLXStateStore.ActivityPayload? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let activeModels = root["active_models"] as? [String: Any],
              let rawModels = activeModels["models"] as? [[String: Any]] else {
            return nil
        }

        let models: [OMLXStateStore.ActivityModel] = rawModels.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }

            let prefilling = item["prefilling"] as? [[String: Any]] ?? []
            var prefillIDs: [String] = []
            var prefillSpeedSum = 0.0
            for p in prefilling {
                if let rid = p["request_id"] as? String { prefillIDs.append(rid) }
                if let spd = doubleValue(p["speed"]), spd > 0 { prefillSpeedSum += spd }
            }

            let generating = item["generating"] as? [[String: Any]] ?? []
            var genIDs: [String] = []
            var genSpeedSum = 0.0
            var genTokensSum = 0
            var promptTokensSum = 0
            for g in generating {
                if let rid = g["request_id"] as? String { genIDs.append(rid) }
                if let tps = doubleValue(g["tokens_per_second"]), tps > 0 { genSpeedSum += tps }
                if let gt = intValue(g["generated_tokens"]), gt > 0 { genTokensSum += gt }
                if let pt = intValue(g["prompt_tokens"]), pt > 0 { promptTokensSum += pt }
            }

            let activities = item["activities"] as? [[String: Any]] ?? []

            return OMLXStateStore.ActivityModel(
                id: id,
                isLoading: (item["is_loading"] as? Bool) ?? false,
                loadingElapsedSeconds: doubleValue(item["loading_elapsed_seconds"]),
                loadingRemainingSeconds: doubleValue(item["loading_remaining_seconds_estimate"]),
                actualSize: doubleValue(item["actual_size"]).flatMap { $0 > 0 ? $0 : nil },
                estimatedSize: doubleValue(item["estimated_size"]).flatMap { $0 > 0 ? $0 : nil },
                pinned: (item["pinned"] as? Bool) ?? false,
                activeRequests: intValue(item["active_requests"]) ?? 0,
                waitingRequests: intValue(item["waiting_requests"]) ?? 0,
                idleSeconds: doubleValue(item["idle_seconds"]),
                ttlRemainingSeconds: doubleValue(item["ttl_remaining_seconds"]),
                prefillingRequestIDs: prefillIDs,
                prefillSpeedTPS: prefillSpeedSum > 0 ? prefillSpeedSum : nil,
                generatingRequestIDs: genIDs,
                generateSpeedTPS: genSpeedSum > 0 ? genSpeedSum : nil,
                generatedTokens: genTokensSum > 0 ? genTokensSum : nil,
                promptTokens: promptTokensSum > 0 ? promptTokensSum : nil,
                hasActivities: !activities.isEmpty
            )
        }

        let pressure = activeModels["memory_pressure"] as? [String: Any]
        return OMLXStateStore.ActivityPayload(
            models: models,
            modelMemoryUsed: doubleValue(activeModels["model_memory_used"]),
            modelMemoryMax: doubleValue(activeModels["model_memory_max"]),
            memoryPressureEnabled: (pressure?["enabled"] as? Bool) ?? false,
            memoryPressureLevel: pressure?["pressure_level"] as? String,
            totalActiveRequests: intValue(activeModels["total_active_requests"]) ?? 0,
            totalWaitingRequests: intValue(activeModels["total_waiting_requests"]) ?? 0
        )
    }

    static func parseModelsStatus(_ data: Data) -> [String: OMLXStateStore.ModelMetadata]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return nil
        }
        var byID: [String: OMLXStateStore.ModelMetadata] = [:]
        for item in models {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let alias = (item["model_alias"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let additional = (item["additional_aliases"] as? [String] ?? []).filter { !$0.isEmpty }
            let modelType = (item["model_type"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            byID[id] = OMLXStateStore.ModelMetadata(
                id: id,
                modelAlias: alias,
                additionalAliases: additional,
                modelType: modelType,
                actualSize: doubleValue(item["actual_size"]).flatMap { $0 > 0 ? $0 : nil },
                estimatedSize: doubleValue(item["estimated_size"]).flatMap { $0 > 0 ? $0 : nil },
                isLoading: (item["is_loading"] as? Bool) ?? false,
                loaded: (item["loaded"] as? Bool) ?? false
            )
        }
        return byID
    }

    static func parseSessionStats(_ data: Data) -> OMLXStateStore.SessionStats? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let totalReqs = intValue(root["total_requests"]) else {
            return nil
        }
        return OMLXStateStore.SessionStats(
            totalRequests: totalReqs,
            avgPrefillTPS: doubleValue(root["avg_prefill_tps"]).flatMap { $0 > 0 ? $0 : nil },
            avgGenerationTPS: doubleValue(root["avg_generation_tps"]).flatMap { $0 > 0 ? $0 : nil },
            totalPromptTokens: intValue(root["total_prompt_tokens"]),
            totalCompletionTokens: intValue(root["total_completion_tokens"]),
            totalCachedTokens: intValue(root["total_cached_tokens"]),
            cacheEfficiency: doubleValue(root["cache_efficiency"]),
            uptimeSeconds: doubleValue(root["uptime_seconds"])
        )
    }

    /// Chooses the headline model when multiple models are resident in oMLX:
    /// active generating > active prefilling > active other > waiting > loading >
    /// most recently used idle (smallest `idle_seconds`, deprioritizing embedding/reranker).
    static func selectPrimaryModel(
        from models: [OMLXStateStore.ActivityModel],
        metadata: [String: OMLXStateStore.ModelMetadata],
        preferredModelID: String?
    ) -> OMLXStateStore.ActivityModel {
        func isAuxiliary(_ id: String) -> Bool {
            guard let t = metadata[id]?.modelType else { return false }
            return t == "embedding" || t == "reranker" || t == "markitdown"
        }

        func rank(_ m: OMLXStateStore.ActivityModel) -> (Int, Double, Int, Int, String) {
            let phaseTier: Int
            if !m.generatingRequestIDs.isEmpty {
                phaseTier = 0
            } else if !m.prefillingRequestIDs.isEmpty {
                phaseTier = 1
            } else if m.activeRequests > 0 || m.hasActivities {
                phaseTier = 2
            } else if m.waitingRequests > 0 {
                phaseTier = 3
            } else if m.isLoading {
                phaseTier = 4
            } else {
                phaseTier = 5
            }
            let auxPenalty = (phaseTier == 5 && isAuxiliary(m.id)) ? 1 : 0
            let idle = m.idleSeconds ?? Double.greatestFiniteMagnitude
            let preferredPenalty = (m.id == preferredModelID) ? 0 : 1
            return (phaseTier, idle, auxPenalty, preferredPenalty, m.id)
        }

        return models.min { lhs, rhs in
            let a = rank(lhs)
            let b = rank(rhs)
            if a.0 != b.0 { return a.0 < b.0 }
            if a.2 != b.2 { return a.2 < b.2 }
            if a.1 != b.1 { return a.1 < b.1 }
            if a.3 != b.3 { return a.3 < b.3 }
            return a.4 < b.4
        }!
    }

    private static func isJSONBool(_ raw: Any?) -> Bool {
        guard let raw else { return false }
        return CFGetTypeID(raw as AnyObject) == CFBooleanGetTypeID()
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if isJSONBool(raw) { return nil }
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber {
            let v = n.doubleValue
            return v.isFinite ? v : nil
        }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if isJSONBool(raw) { return nil }
        if let i = raw as? Int { return i }
        if let d = raw as? Double, d.isFinite { return Int(d) }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
