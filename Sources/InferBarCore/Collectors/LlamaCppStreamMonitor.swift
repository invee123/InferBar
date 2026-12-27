import Foundation

// MARK: - LlamaCppStreamMonitor

/// Connects to `llama-swap`'s SSE stream (`GET /api/events`) and keeps a thread-safe
/// snapshot of live inference state, friendly model names, and tok/s metrics from
/// `/api/metrics/activity`.
///
/// Cache
/// ─────
/// Writes atomically to ~/Library/Caches/InferBar/llamacpp_stats.json
/// after every meaningful update so CLI or relaunches can hydrate immediately.
final class LlamaCppStreamMonitor: NSObject, URLSessionDataDelegate {

    static let shared = LlamaCppStreamMonitor()

    static func debugLog(_ msg: String) {
        if ProcessInfo.processInfo.environment["SYSMON_DEBUG"] == "1" {
            NSLog("%@", "[LlamaCppStreamMonitor] \(msg)")
        }
    }

    // MARK: - Configuration (env-overridable)

    static var resolvedBaseURL: String {
        var base = ProcessInfo.processInfo.environment["LLAMACPP_URL"] ?? "http://127.0.0.1:8080"
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    /// Fetches the activity endpoint; injectable so tests never touch the network.
    typealias ActivityLoader = (URLRequest, @escaping (Data?, URLResponse?) -> Void) -> Void

    private let rateDisplayTTL: TimeInterval
    private let staleInflightTimeout: TimeInterval
    private let cacheDirectory: URL
    private let loadActivity: ActivityLoader

    init(
        rateDisplayTTL: TimeInterval? = nil,
        staleInflightTimeout: TimeInterval? = nil,
        cacheDirectory: URL? = nil,
        activityLoader: ActivityLoader? = nil
    ) {
        let env = ProcessInfo.processInfo.environment
        self.rateDisplayTTL = rateDisplayTTL
            ?? Double(env["LLAMACPP_RATE_DISPLAY_TTL_SEC"] ?? "1800") ?? 1800
        self.staleInflightTimeout = staleInflightTimeout
            ?? Double(env["LLAMACPP_INFLIGHT_TIMEOUT_SEC"] ?? "180") ?? 180
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDir
        self.loadActivity = activityLoader ?? { request, completion in
            URLSession.shared.dataTask(with: request) { data, response, _ in
                completion(data, response)
            }.resume()
        }
        super.init()
    }

    // MARK: - State

    private struct PerfState {
        var activeModelID: String?
        var inferenceActive = false
        var inFlight = 0
        var tokensPerSec: Double?
        var promptTokensPerSec: Double?
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var durationMs: Int?
        var lastRequestAt: Date?

        func toDictionary() -> [String: Any] {
            var d: [String: Any] = [:]
            if let activeModelID { d["active_model_id"] = activeModelID }
            d["inference_active"] = inferenceActive
            d["in_flight_requests"] = Double(inFlight)
            if let tokensPerSec { d["tokens_per_sec"] = tokensPerSec }
            if let promptTokensPerSec { d["prompt_tokens_per_sec"] = promptTokensPerSec }
            if let promptTokens { d["prompt_tokens"] = Double(promptTokens) }
            if let completionTokens { d["completion_tokens"] = Double(completionTokens) }
            if let cachedTokens { d["cached_tokens"] = Double(cachedTokens) }
            if let durationMs { d["duration_ms"] = Double(durationMs) }
            if let lastRequestAt { d["last_request_at"] = LlamaCppStreamMonitor.iso8601(from: lastRequestAt) }
            d["source"] = "llama-swap-events"
            return d
        }

        mutating func clearRates() {
            tokensPerSec = nil
            promptTokensPerSec = nil
            promptTokens = nil
            completionTokens = nil
            cachedTokens = nil
            durationMs = nil
        }
    }

    private struct SlotProgress {
        var taskID: Int
        var modelID: String
        var lastSampleAt: Date
        var promptStartAt: Date?
        var promptStartTokens: Int
        var lastPromptProcessed: Int
        var decodeStartAt: Date?
        var decodeStartTokens: Int
        var lastDecoded: Int
    }

    private let lock = NSRecursiveLock()
    private var isRunning = false
    private var state = PerfState()
    private var slotProgress: SlotProgress?
    private var lastSlotPollAt: Date?
    private var modelNames: [String: String] = [:]
    private var loadedModels: [String] = []
    private var loadingModels: [String] = []
    private var inFlightRequests: [String: String] = [:] // request id -> model id
    private var didInitialActivityFetch = false

    private var session: URLSession?
    private var sseTask: URLSessionDataTask?
    private var sseBuffer = Data()
    private var reconnectCount = 0
    private var reconnectTimer: DispatchSourceTimer?
    private var activityFetchInFlight = false
    private var activityFetchNeedsRerun = false

    // MARK: - Public API

    /// Idempotent start — safe to call at app launch and from collector polls.
    func startIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard !isRunning else { return }
        isRunning = true
        hydrateFromCacheLocked()
        Self.debugLog("startIfNeeded — connecting to \(Self.resolvedBaseURL)/api/events")
        connectLocked()
    }

    /// Closes the SSE stream, cancels reconnect timers, and flushes idle state to cache.
    func stop() {
        lock.lock(); defer { lock.unlock() }
        isRunning = false
        reconnectTimer?.cancel()
        reconnectTimer = nil
        disconnectLocked()
        inFlightRequests.removeAll()
        slotProgress = nil
        state.inFlight = 0
        state.inferenceActive = false
        if state.lastRequestAt != nil {
            writeCacheLocked()
        }
    }

    func displayName(for modelID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let name = modelNames[modelID]
        return (name?.isEmpty == false) ? name : nil
    }

    /// Returns a snapshot of perf metrics, omitting stale rates if a different model
    /// is currently loaded and no inference is active.
    func snapshotPerf(loadedModels externalLoaded: [String] = [], now: Date = Date()) -> Metrics? {
        lock.lock()
        let effectiveLoaded = externalLoaded.isEmpty ? self.loadedModels : externalLoaded
        let live = buildLiveSnapshotLocked(now: now, loadedModels: effectiveLoaded)
        lock.unlock()

        if let live { return live }
        return Self.readCache(
            from: cacheFileURL, ttl: rateDisplayTTL, loadedModels: effectiveLoaded, now: now
        )
    }

    /// Polls upstream `llama-server /slots` (throttled to >= 0.45s) to measure live
    /// prefill and decode tok/s while a request is running.
    func pollSlotsIfNeeded(proxyURL: String, modelID: String) {
        let now = Date()
        lock.lock()
        if let last = lastSlotPollAt, now.timeIntervalSince(last) < 0.45 {
            lock.unlock()
            return
        }
        lastSlotPollAt = now
        lock.unlock()

        var cleanBase = proxyURL
        while cleanBase.hasSuffix("/") { cleanBase.removeLast() }
        guard let url = URL(string: cleanBase + "/slots") else { return }

        var req = URLRequest(url: url)
        req.timeoutInterval = 0.8

        let sem = DispatchSemaphore(value: 0)
        var resultData: Data?
        var statusCode = 0
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            resultData = data
            sem.signal()
        }
        task.resume()
        guard sem.wait(timeout: .now() + 1.2) == .success else {
            task.cancel()
            return
        }
        guard statusCode == 200,
              let data = resultData,
              let slots = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return
        }

        applySlots(slots, modelID: modelID, now: Date())
    }

    /// Turns two successive `/slots` payloads for the same task into live tok/s.
    func applySlots(_ slots: [[String: Any]], modelID: String, now sampleTime: Date) {
        let activeSlot = slots.first { ($0["is_processing"] as? Bool) == true }

        lock.lock()
        defer { lock.unlock() }

        guard let slot = activeSlot else {
            slotProgress = nil
            endSlotTurnLocked(modelID: modelID)
            return
        }

        let taskID = (slot["id_task"] as? Int) ?? (slot["id_task"] as? Double).map { Int($0) } ?? 0
        let promptProcessed = (slot["n_prompt_tokens_processed"] as? Int)
            ?? (slot["n_prompt_tokens_processed"] as? Double).map { Int($0) }
            ?? 0
        let nextTokenArr = slot["next_token"] as? [[String: Any]]
        let decoded = (nextTokenArr?.first?["n_decoded"] as? Int)
            ?? (nextTokenArr?.first?["n_decoded"] as? Double).map { Int($0) }
            ?? 0

        if let prevModel = state.activeModelID, prevModel != modelID {
            state.clearRates()
        }
        state.inferenceActive = true
        state.inFlight = max(state.inFlight, 1)
        state.activeModelID = modelID
        state.lastRequestAt = sampleTime

        if let prev = slotProgress, prev.taskID == taskID && prev.modelID == modelID {
            var updated = prev
            if promptProcessed > prev.lastPromptProcessed {
                let startAt: Date
                let startTokens: Int
                if let existingStart = prev.promptStartAt {
                    startAt = existingStart
                    startTokens = prev.promptStartTokens
                } else {
                    startAt = prev.lastSampleAt
                    startTokens = prev.lastPromptProcessed
                    updated.promptStartAt = startAt
                    updated.promptStartTokens = startTokens
                }
                let elapsed = sampleTime.timeIntervalSince(startAt)
                if elapsed >= 0.25 {
                    state.promptTokensPerSec = Double(promptProcessed - startTokens) / elapsed
                }
            }

            if decoded > prev.lastDecoded {
                let startAt: Date
                let startTokens: Int
                if let existingStart = prev.decodeStartAt {
                    startAt = existingStart
                    startTokens = prev.decodeStartTokens
                } else {
                    startAt = prev.lastSampleAt
                    startTokens = prev.lastDecoded
                    updated.decodeStartAt = startAt
                    updated.decodeStartTokens = startTokens
                }
                let elapsed = sampleTime.timeIntervalSince(startAt)
                if elapsed >= 0.25 {
                    state.tokensPerSec = Double(decoded - startTokens) / elapsed
                }
                state.completionTokens = decoded
            }

            updated.lastSampleAt = sampleTime
            updated.lastPromptProcessed = promptProcessed
            updated.lastDecoded = decoded
            slotProgress = updated
            writeCacheLocked()
        } else {
            slotProgress = SlotProgress(
                taskID: taskID,
                modelID: modelID,
                lastSampleAt: sampleTime,
                promptStartAt: promptProcessed > 0 ? sampleTime : nil,
                promptStartTokens: promptProcessed,
                lastPromptProcessed: promptProcessed,
                decodeStartAt: decoded > 0 ? sampleTime : nil,
                decodeStartTokens: decoded,
                lastDecoded: decoded
            )
            writeCacheLocked()
        }
    }

    /// Idle slots mean the turn they reported is over. A standalone llama-server
    /// sends nothing else to say so; llama-swap's inflight events win while they
    /// still track a request. Caller must hold `lock`.
    private func endSlotTurnLocked(modelID: String) {
        guard inFlightRequests.isEmpty else { return }
        // A one-shot CLI run starts with empty memory, so a flag an earlier run
        // left behind is only in the cache.
        let cached = state.lastRequestAt == nil
            ? Self.readCache(from: cacheFileURL, ttl: rateDisplayTTL)
            : nil
        if cached?["inference_active"]?.bool == true, cached?["active_model_id"]?.string == modelID {
            hydrateFromCacheLocked() // loads as idle
        } else if !state.inferenceActive && state.inFlight == 0 {
            return
        }
        state.inferenceActive = false
        state.inFlight = 0
        writeCacheLocked()
    }

    // MARK: - Cache path & serialization

    private static var defaultCacheDir: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("InferBar")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var cacheFile: URL {
        defaultCacheDir.appendingPathComponent("llamacpp_stats.json")
    }

    private var cacheFileURL: URL {
        cacheDirectory.appendingPathComponent("llamacpp_stats.json")
    }

    private static func iso8601(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    private func hydrateFromCacheLocked() {
        guard let data = try? Data(contentsOf: cacheFileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let ts = obj["last_request_at"] as? String, let date = Self.parseISO8601(ts) {
            if Date().timeIntervalSince(date) > rateDisplayTTL { return }
            state.lastRequestAt = date
        }
        if let id = obj["active_model_id"] as? String { state.activeModelID = id }
        if let tps = obj["tokens_per_sec"] as? Double { state.tokensPerSec = tps }
        if let ptps = obj["prompt_tokens_per_sec"] as? Double { state.promptTokensPerSec = ptps }
        if let pt = obj["prompt_tokens"] as? Double { state.promptTokens = Int(pt) }
        if let ct = obj["completion_tokens"] as? Double { state.completionTokens = Int(ct) }
        if let cached = obj["cached_tokens"] as? Double { state.cachedTokens = Int(cached) }
        if let dur = obj["duration_ms"] as? Double { state.durationMs = Int(dur) }
        state.inferenceActive = false
        state.inFlight = 0
    }

    static func readCache(
        from url: URL? = nil,
        ttl: TimeInterval = 1800,
        loadedModels: [String] = [],
        now: Date = Date()
    ) -> Metrics? {
        guard let data = try? Data(contentsOf: url ?? cacheFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        if let ts = obj["last_request_at"] as? String,
           let date = parseISO8601(ts),
           now.timeIntervalSince(date) > ttl {
            return nil
        }

        let activeModelID = obj["active_model_id"] as? String
        let inferenceActive = obj["inference_active"] as? Bool ?? false
        let ratesBelongToLoaded = loadedModels.isEmpty
            || inferenceActive
            || (activeModelID.map { loadedModels.contains($0) } ?? false)

        var m: Metrics = [:]
        if let activeModelID, !activeModelID.isEmpty, ratesBelongToLoaded {
            m["active_model_id"] = .str(activeModelID)
        }
        m["inference_active"] = .bool(inferenceActive)
        if let inFlight = obj["in_flight_requests"] as? Double {
            m["in_flight_requests"] = .num(inFlight)
        }

        if ratesBelongToLoaded {
            if let tps = obj["tokens_per_sec"] as? Double { m["tokens_per_sec"] = .num(rounded(tps, 1)) }
            if let ptps = obj["prompt_tokens_per_sec"] as? Double { m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1)) }
            if let pt = obj["prompt_tokens"] as? Double { m["prompt_tokens"] = .num(pt) }
            if let ct = obj["completion_tokens"] as? Double { m["completion_tokens"] = .num(ct) }
            if let cached = obj["cached_tokens"] as? Double { m["cached_tokens"] = .num(cached) }
            if let dur = obj["duration_ms"] as? Double { m["duration_ms"] = .num(dur) }
            if let lra = obj["last_request_at"] as? String { m["last_request_at"] = .str(lra) }
        }
        if let source = obj["source"] as? String { m["source"] = .str(source) }

        return m.isEmpty ? nil : m
    }

    private func writeCacheLocked() {
        guard let data = try? JSONSerialization.data(withJSONObject: state.toDictionary(), options: []) else { return }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let url = cacheFileURL
        let tmpURL = URL(fileURLWithPath: url.path + ".tmp", isDirectory: false)
        _ = try? data.write(to: tmpURL)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmpURL)
    }

    private func buildLiveSnapshotLocked(now: Date, loadedModels: [String]) -> Metrics? {
        guard isRunning || slotProgress != nil || state.lastRequestAt != nil else { return nil }
        guard let lastRequestAt = state.lastRequestAt else {
            if state.inferenceActive || state.inFlight > 0 {
                var m: Metrics = [:]
                if let active = state.activeModelID, !active.isEmpty {
                    m["active_model_id"] = .str(active)
                }
                m["inference_active"] = .bool(true)
                m["in_flight_requests"] = .num(Double(state.inFlight))
                m["source"] = .str("llama-swap-events")
                return m
            }
            return nil
        }

        let age = now.timeIntervalSince(lastRequestAt)
        if age > staleInflightTimeout, state.inFlight > 0 || state.inferenceActive {
            state.inFlight = 0
            state.inferenceActive = false
            inFlightRequests.removeAll()
            writeCacheLocked()
        }

        let freshlyActive = state.inferenceActive || state.inFlight > 0
        if age > rateDisplayTTL && !freshlyActive { return nil }

        let ratesBelongToLoaded = loadedModels.isEmpty
            || freshlyActive
            || (state.activeModelID.map { loadedModels.contains($0) } ?? false)

        var m: Metrics = [:]
        if let active = state.activeModelID, !active.isEmpty, ratesBelongToLoaded {
            m["active_model_id"] = .str(active)
        }
        m["inference_active"] = .bool(freshlyActive)
        m["in_flight_requests"] = .num(Double(state.inFlight))

        if ratesBelongToLoaded {
            if let tps = state.tokensPerSec { m["tokens_per_sec"] = .num(rounded(tps, 1)) }
            if let ptps = state.promptTokensPerSec { m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1)) }
            if let pt = state.promptTokens { m["prompt_tokens"] = .num(Double(pt)) }
            if let ct = state.completionTokens { m["completion_tokens"] = .num(Double(ct)) }
            if let cached = state.cachedTokens { m["cached_tokens"] = .num(Double(cached)) }
            if let dur = state.durationMs { m["duration_ms"] = .num(Double(dur)) }
            m["last_request_at"] = .str(Self.iso8601(from: lastRequestAt))
        }
        m["source"] = .str("llama-swap-events")
        return m
    }

    // MARK: - SSE connection & reconnect

    private func connectLocked() {
        guard isRunning else { return }
        disconnectLocked()

        guard let url = URL(string: Self.resolvedBaseURL + "/api/events") else {
            scheduleReconnectLocked()
            return
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = .infinity
        cfg.timeoutIntervalForResource = .infinity
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

        let queue = OperationQueue()
        queue.name = "com.inferbar.llamacpp-sse"
        queue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        self.session = session
        self.sseBuffer = Data()
        self.didInitialActivityFetch = false

        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = .infinity

        let task = session.dataTask(with: req)
        self.sseTask = task
        task.resume()
    }

    private func disconnectLocked() {
        sseTask?.cancel()
        sseTask = nil
        session?.invalidateAndCancel()
        session = nil
        sseBuffer.removeAll(keepingCapacity: false)
    }

    private func scheduleReconnectLocked() {
        reconnectTimer?.cancel()
        reconnectTimer = nil

        let backoff: TimeInterval
        switch reconnectCount {
        case 0:  backoff = 2
        case 1:  backoff = 5
        case 2:  backoff = 15
        default: backoff = 30
        }
        reconnectCount += 1
        Self.debugLog("reconnect in \(Int(backoff))s (attempt \(reconnectCount))")

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + backoff)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            self.reconnectTimer = nil
            guard self.isRunning else { return }
            self.connectLocked()
        }
        reconnectTimer = timer
        timer.resume()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            Self.debugLog("SSE HTTP status \(http.statusCode) — cancelling")
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard dataTask === self.sseTask else {
            lock.unlock()
            return
        }
        sseBuffer.append(data)
        let lines = Self.drainLines(from: &sseBuffer)
        lock.unlock()

        for line in lines {
            handleSSELine(line)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); defer { lock.unlock() }
        guard task === self.sseTask else { return }

        if let error {
            Self.debugLog("SSE closed: \(error.localizedDescription)")
        } else {
            Self.debugLog("SSE closed by server")
        }

        disconnectLocked()
        inFlightRequests.removeAll()
        state.inFlight = 0
        state.inferenceActive = false
        writeCacheLocked()

        guard isRunning else { return }
        scheduleReconnectLocked()
    }

    // MARK: - SSE Event Handling

    /// Removes and returns every complete line; a partial tail stays buffered.
    static func drainLines(from buffer: inout Data) -> [String] {
        var lines: [String] = []
        while let nlIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
            buffer.removeSubrange(buffer.startIndex...nlIndex)
            if var line = String(data: lineData, encoding: .utf8) {
                if line.hasSuffix("\r") { line.removeLast() }
                lines.append(line)
            }
        }
        return lines
    }

    func handleSSELine(_ line: String) {
        guard line.hasPrefix("data:") else { return }
        var payload = String(line.dropFirst(5))
        if payload.hasPrefix(" ") { payload.removeFirst() }
        guard !payload.isEmpty,
              let outerData = payload.data(using: .utf8),
              let outer = try? JSONSerialization.jsonObject(with: outerData) as? [String: Any],
              let eventType = outer["type"] as? String else { return }

        let innerObject: Any?
        if let innerString = outer["data"] as? String,
           let innerData = innerString.data(using: .utf8) {
            innerObject = try? JSONSerialization.jsonObject(with: innerData)
        } else {
            innerObject = outer["data"]
        }

        switch eventType {
        case "modelStatus":
            if let arr = innerObject as? [[String: Any]] {
                handleModelStatus(arr)
            }
        case "inflight":
            if let dict = innerObject as? [String: Any] {
                handleInflight(dict)
            }
        case "activity":
            fetchLatestActivityAsync()
        default:
            break
        }
    }

    private func handleModelStatus(_ models: [[String: Any]]) {
        var shouldFetchInitial = false
        lock.lock()
        reconnectCount = 0

        var names: [String: String] = [:]
        var ready: [String] = []
        var starting: [String] = []

        for item in models {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            if let name = item["name"] as? String, !name.isEmpty {
                names[id] = name
            }
            let st = item["state"] as? String ?? ""
            if st == "ready" {
                ready.append(id)
            } else if st == "starting" {
                starting.append(id)
            }
        }

        modelNames = names
        loadedModels = ready
        loadingModels = starting

        if !didInitialActivityFetch {
            didInitialActivityFetch = true
            shouldFetchInitial = true
        }
        lock.unlock()

        if shouldFetchInitial {
            fetchLatestActivityAsync()
        }
    }

    private func handleInflight(_ dict: [String: Any]) {
        var shouldFetchCompletion = false

        lock.lock()
        reconnectCount = 0
        let prevCount = inFlightRequests.count
        let op = dict["operation"] as? String ?? ""
        var changedModel: String?

        switch op {
        case "snapshot":
            inFlightRequests.removeAll()
            if let requests = dict["requests"] as? [[String: Any]] {
                for r in requests {
                    if let id = r["id"] as? String, let model = r["model"] as? String {
                        inFlightRequests[id] = model
                        changedModel = model
                    }
                }
            }
        case "upsert":
            if let r = dict["request"] as? [String: Any],
               let id = r["id"] as? String,
               let model = r["model"] as? String {
                inFlightRequests[id] = model
                changedModel = model
            }
        case "remove":
            if let id = dict["id"] as? String {
                inFlightRequests.removeValue(forKey: id)
            }
        default:
            break
        }

        let newCount = inFlightRequests.count
        state.inFlight = newCount
        state.inferenceActive = newCount > 0

        if prevCount == 0 && newCount > 0 {
            if let changedModel, !changedModel.isEmpty {
                if let prevModel = state.activeModelID, prevModel != changedModel {
                    state.clearRates()
                }
                state.activeModelID = changedModel
            }
            state.lastRequestAt = Date()
        } else if newCount > 0, let changedModel, !changedModel.isEmpty {
            if let prevModel = state.activeModelID, prevModel != changedModel {
                state.clearRates()
            }
            state.activeModelID = changedModel
            state.lastRequestAt = Date()
        } else if prevCount > 0 && newCount == 0 {
            state.lastRequestAt = Date()
            shouldFetchCompletion = true
        }

        writeCacheLocked()
        lock.unlock()

        if shouldFetchCompletion {
            fetchLatestActivityAsync()
        }
    }

    // MARK: - Activity Metrics Fetching

    private func fetchLatestActivityAsync() {
        lock.lock()
        if activityFetchInFlight {
            activityFetchNeedsRerun = true
            lock.unlock()
            return
        }
        activityFetchInFlight = true
        let base = Self.resolvedBaseURL
        let preferred = loadedModels
        lock.unlock()

        guard let url = URL(string: base + "/api/metrics/activity?limit=5") else {
            lock.lock(); activityFetchInFlight = false; lock.unlock()
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0

        loadActivity(req) { [weak self] data, response in
            guard let self else { return }
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let parsed = Self.parseActivityPayload(data, preferredModels: preferred, ttl: self.rateDisplayTTL) {
                self.lock.lock()
                let shouldApply = !self.state.inferenceActive
                    || (parsed.model == self.state.activeModelID
                        && self.state.tokensPerSec == nil
                        && self.state.promptTokensPerSec == nil)
                if shouldApply {
                    self.state.activeModelID = parsed.model
                    self.state.tokensPerSec = parsed.tokensPerSec
                    self.state.promptTokensPerSec = parsed.promptTokensPerSec
                    self.state.promptTokens = parsed.promptTokens
                    self.state.completionTokens = parsed.completionTokens
                    self.state.cachedTokens = parsed.cachedTokens
                    self.state.durationMs = parsed.durationMs
                    if self.state.lastRequestAt == nil || parsed.timestamp > self.state.lastRequestAt! {
                        self.state.lastRequestAt = parsed.timestamp
                    }
                    self.writeCacheLocked()
                } else if self.state.lastRequestAt == nil || parsed.timestamp > self.state.lastRequestAt! {
                    self.state.lastRequestAt = parsed.timestamp
                    self.writeCacheLocked()
                }
                self.lock.unlock()
            }

            self.lock.lock()
            self.activityFetchInFlight = false
            let rerun = self.activityFetchNeedsRerun
            self.activityFetchNeedsRerun = false
            self.lock.unlock()

            if rerun {
                self.fetchLatestActivityAsync()
            }
        }
    }

    /// Synchronous activity lookup used by CLI one-shot `snapshot --json` when no stream is running.
    static func fetchLatestActivitySync(baseURL: String, preferredModels: [String], ttl: TimeInterval = 1800) -> Metrics? {
        guard let url = URL(string: baseURL + "/api/metrics/activity?limit=5") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5

        let sem = DispatchSemaphore(value: 0)
        var resultData: Data?
        var statusCode = 0
        URLSession.shared.dataTask(with: req) { d, resp, _ in
            statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            resultData = d
            sem.signal()
        }.resume()

        guard sem.wait(timeout: .now() + 2.0) == .success,
              statusCode == 200,
              let data = resultData,
              let parsed = parseActivityPayload(data, preferredModels: preferredModels, ttl: ttl) else {
            return nil
        }

        var m: Metrics = [:]
        m["active_model_id"] = .str(parsed.model)
        if let tps = parsed.tokensPerSec { m["tokens_per_sec"] = .num(rounded(tps, 1)) }
        if let ptps = parsed.promptTokensPerSec { m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1)) }
        if let pt = parsed.promptTokens { m["prompt_tokens"] = .num(Double(pt)) }
        if let ct = parsed.completionTokens { m["completion_tokens"] = .num(Double(ct)) }
        if let cached = parsed.cachedTokens { m["cached_tokens"] = .num(Double(cached)) }
        if let dur = parsed.durationMs { m["duration_ms"] = .num(Double(dur)) }
        m["last_request_at"] = .str(iso8601(from: parsed.timestamp))
        m["source"] = .str("llama-swap-activity")
        return m
    }

    private struct ParsedActivity {
        let model: String
        let timestamp: Date
        let tokensPerSec: Double?
        let promptTokensPerSec: Double?
        let promptTokens: Int?
        let completionTokens: Int?
        let cachedTokens: Int?
        let durationMs: Int?
    }

    private static func parseActivityPayload(_ data: Data, preferredModels: [String], ttl: TimeInterval) -> ParsedActivity? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]] else { return nil }

        let now = Date()
        for entry in entries {
            guard let status = entry["resp_status_code"] as? Int, status == 200,
                  let model = entry["model"] as? String, !model.isEmpty,
                  let tsStr = entry["timestamp"] as? String,
                  let ts = parseISO8601(tsStr),
                  now.timeIntervalSince(ts) <= ttl,
                  let tokens = entry["tokens"] as? [String: Any] else {
                continue
            }

            if !preferredModels.isEmpty && !preferredModels.contains(model) {
                continue
            }

            let tps = (tokens["tokens_per_second"] as? Double).flatMap { $0 > 0 ? $0 : nil }
            let ptps = (tokens["prompt_per_second"] as? Double).flatMap { $0 > 0 ? $0 : nil }
            guard tps != nil || ptps != nil else { continue }

            let pt = (tokens["input_tokens"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
            let ct = (tokens["output_tokens"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
            let cached = (tokens["cache_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let dur = (entry["duration_ms"] as? Int).flatMap { $0 >= 0 ? $0 : nil }

            return ParsedActivity(
                model: model,
                timestamp: ts,
                tokensPerSec: tps,
                promptTokensPerSec: ptps,
                promptTokens: pt,
                completionTokens: ct,
                cachedTokens: cached,
                durationMs: dur
            )
        }
        return nil
    }
}
