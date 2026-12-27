import Foundation

// MARK: - LMStudioStreamMonitor

/// Reads the NDJSON output of `lms log stream` and keeps a thread-safe snapshot
/// of live inference metrics (tok/s, TTFT, token counts).
///
/// Lifecycle
/// ─────────
/// 1. Resolve `lms` binary via PATH → ~/.lmstudio/bin/lms fallback.
/// 2. Spawn `lms log stream --source model --filter input,output --stats --json`.
/// 3. Background thread blocks on stdout; parses NDJSON events.
/// 4. On exit / error: clears perf state, schedules reconnect with backoff
///    (2 s → 5 s → 15 s → 30 s cap).
///
/// Cache
/// ─────
/// Writes atomically to ~/Library/Caches/InferBar/lmstudio_stats.json
/// after every meaningful update so the CLI can read stale-but-fresh data
/// without spawning its own stream.

final class LMStudioStreamMonitor {

    static let shared = LMStudioStreamMonitor()

    static func debugLog(_ msg: String) {
        if ProcessInfo.processInfo.environment["SYSMON_DEBUG"] == "1" {
            NSLog("%@", "[LMStudioStreamMonitor] \(msg)")
        }
    }

    static let streamArguments = [
        "log", "stream",
        "--source", "model",
        "--filter", "input,output",
        "--stats",
        "--json"
    ]

    // MARK: - Public API

    /// Idempotent start — safe to call from app launch and from first collector poll.
    func startIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard !isRunning else { return }
        isRunning = true
        hydrateFromCacheLocked()
        Self.debugLog("startIfNeeded — spawning lms log stream")
        spawnProcessLocked()
    }

    /// Cleanly terminates the `lms log stream` subprocess, cancels reconnect timers,
    /// clears the PID file, and flushes idle state to cache.
    func stop() {
        lock.lock(); defer { lock.unlock() }
        isRunning = false
        reconnectTimer?.cancel()
        reconnectTimer = nil
        killExistingProcessLocked()
        state.inferenceActive = false
        state.inFlight = 0
        if state.lastRequestAt != nil {
            writeCacheLocked()
        }
    }

    /// Seed in-memory rates from disk so the popover isn't blank after relaunch.
    private func hydrateFromCacheLocked(now: Date = Date()) {
        let url = cacheFileURL
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let ts = obj["last_request_at"] as? String, let date = Self.parseISO8601(ts) {
            if now.timeIntervalSince(date) > rateDisplayTTL { return }
            state.lastRequestAt = date
            state.lastOutput = date
        }
        if let id = obj["active_model_id"] as? String { state.activeModelID = id }
        if let tps = obj["tokens_per_sec"] as? Double { state.tokensPerSec = tps }
        if let ptps = obj["prompt_tokens_per_sec"] as? Double { state.promptTokensPerSec = ptps }
        if let ttft = obj["ttft_ms"] as? Double { state.ttftMs = ttft }
        if let pt = obj["prompt_tokens"] as? Double { state.promptTokens = Int(pt) }
        if let ct = obj["completion_tokens"] as? Double { state.completionTokens = Int(ct) }
        if state.promptTokensPerSec == nil,
           let pt = state.promptTokens, let ttftMs = state.ttftMs, ttftMs > 1 {
            state.promptTokensPerSec = Double(pt) / (ttftMs / 1000.0)
        }
        state.inferenceActive = false
        state.inFlight = 0
    }

    /// Returns a snapshot of perf metrics.
    ///
    /// - `statsTTL` (default 120s): window where `inference_active` can stay true when idle.
    /// - `rateDisplayTTL` (default 30m): how long last read/out rates stay visible after idle.
    /// - GUI falls back to the on-disk cache when in-memory state is empty (e.g. just relaunched).
    func snapshotPerf(now: Date = Date()) -> Metrics? {
        lock.lock()
        let live = buildLiveSnapshotLocked(now: now)
        lock.unlock()

        if let live { return live }

        // Memory empty/expired — still show last rates from cache after relaunch.
        return Self.readCache(from: cacheFileURL, ttl: rateDisplayTTL, now: now)
    }

    /// Caller must hold `lock` for the in-memory branch.
    private func buildLiveSnapshotLocked(now: Date) -> Metrics? {
        guard let lastRequestAt = state.lastRequestAt else { return nil }
        let age = now.timeIntervalSince(lastRequestAt)

        if age > staleInflightTimeout, state.inFlight > 0 || state.inferenceActive {
            state.inFlight = 0
            state.inferenceActive = false
            writeCacheLocked()
        }
        // Drop everything after the long display window.
        if age > rateDisplayTTL { return nil }

        // Trust inferenceActive from partial/full input; don't require inFlight
        // (partial input sets active before inFlight bumps).
        let freshlyActive = state.inferenceActive || state.inFlight > 0

        var m: Metrics = [:]
        if let modelID = state.activeModelID, !modelID.isEmpty {
            m["active_model_id"] = .str(modelID)
        }
        m["inference_active"] = .bool(freshlyActive)
        m["in_flight_requests"] = .num(Double(state.inFlight))

        // Keep last read/out rates visible for rateDisplayTTL (not just statsTTL).
        if let tps = state.tokensPerSec { m["tokens_per_sec"] = .num(rounded(tps, 1)) }
        if let ptps = state.promptTokensPerSec { m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1)) }
        if let ttft = state.ttftMs { m["ttft_ms"] = .num(rounded(ttft, 2)) }
        if let pt = state.promptTokens { m["prompt_tokens"] = .num(Double(pt)) }
        if let ct = state.completionTokens { m["completion_tokens"] = .num(Double(ct)) }

        m["last_request_at"] = .str(Self.iso8601(from: lastRequestAt))
        m["source"] = .str("lms-log-stream")
        return m
    }

    // MARK: - Cache path

    private static var defaultCacheDir: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("InferBar")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var cacheFile: URL {
        defaultCacheDir.appendingPathComponent("lmstudio_stats.json")
    }

    private var cacheFileURL: URL {
        cacheDirectory.appendingPathComponent("lmstudio_stats.json")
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

    /// Read the atomic cache file if it exists and is within TTL. Used by CLI one-shot.
    static func readCache(
        from url: URL? = nil,
        ttl: TimeInterval = 120,
        now: Date = Date()
    ) -> Metrics? {
        let targetURL = url ?? cacheFile
        guard let data = try? Data(contentsOf: targetURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        if let ts = obj["last_request_at"] as? String,
           let date = parseISO8601(ts),
           now.timeIntervalSince(date) > ttl {
            return nil
        }

        var m: Metrics = [:]
        if let activeModelID = obj["active_model_id"] as? String { m["active_model_id"] = .str(activeModelID) }
        if let inferenceActive = obj["inference_active"] as? Bool { m["inference_active"] = .bool(inferenceActive) }
        if let inFlight = obj["in_flight_requests"] as? Double { m["in_flight_requests"] = .num(inFlight) }
        if let tps = obj["tokens_per_sec"] as? Double { m["tokens_per_sec"] = .num(rounded(tps, 1)) }
        if let ptps = obj["prompt_tokens_per_sec"] as? Double {
            m["prompt_tokens_per_sec"] = .num(rounded(ptps, 1))
        } else if let pt = obj["prompt_tokens"] as? Double,
                  let ttft = obj["ttft_ms"] as? Double, ttft > 1 {
            m["prompt_tokens_per_sec"] = .num(rounded(pt / (ttft / 1000.0), 1))
        }
        if let ttft = obj["ttft_ms"] as? Double { m["ttft_ms"] = .num(rounded(ttft, 2)) }
        if let pt = obj["prompt_tokens"] as? Double { m["prompt_tokens"] = .num(pt) }
        if let ct = obj["completion_tokens"] as? Double { m["completion_tokens"] = .num(ct) }
        if let lra = obj["last_request_at"] as? String { m["last_request_at"] = .str(lra) }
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

    // MARK: - TTL configuration (env-overridable)

    private let statsTTL: TimeInterval
    private let rateDisplayTTL: TimeInterval
    private let staleInflightTimeout: TimeInterval
    private let cacheDirectory: URL
    private let pidTracker: PIDFileTracker

    init(
        statsTTL: TimeInterval? = nil,
        rateDisplayTTL: TimeInterval? = nil,
        staleInflightTimeout: TimeInterval? = nil,
        cacheDirectory: URL? = nil,
        pidTracker: PIDFileTracker? = nil
    ) {
        let env = ProcessInfo.processInfo.environment
        self.statsTTL = statsTTL ?? Double(env["LMSTUDIO_STATS_TTL_SEC"] ?? "120") ?? 120
        self.rateDisplayTTL = rateDisplayTTL ?? Double(env["LMSTUDIO_RATE_DISPLAY_TTL_SEC"] ?? "1800") ?? 1800
        self.staleInflightTimeout = staleInflightTimeout ?? Double(env["LMSTUDIO_INFLIGHT_TIMEOUT_SEC"] ?? "180") ?? 180
        let dir = cacheDirectory ?? Self.defaultCacheDir
        self.cacheDirectory = dir
        self.pidTracker = pidTracker ?? PIDFileTracker(
            pidFileURL: dir.appendingPathComponent("lms_stream.pid"),
            expectedExecutableName: "lms",
            expectedArguments: Self.streamArguments
        )
    }

    // MARK: - State

    private struct PerfState {
        var activeModelID: String?
        var inferenceActive = false
        var inFlight = 0
        /// Decode / generation rate from LM Studio `tokensPerSecond`.
        var tokensPerSec: Double?
        /// Prefill / prompt-read estimate: promptTokensCount / timeToFirstTokenSec.
        var promptTokensPerSec: Double?
        var ttftMs: Double?
        var promptTokens: Int?
        var completionTokens: Int?
        var lastRequestAt: Date?
        var lastOutput: Date?

        func toDictionary() -> [String: Any] {
            var d: [String: Any] = [:]
            if let activeModelID { d["active_model_id"] = activeModelID }
            d["inference_active"] = inferenceActive
            d["in_flight_requests"] = Double(inFlight)
            if let tokensPerSec { d["tokens_per_sec"] = tokensPerSec }
            if let promptTokensPerSec { d["prompt_tokens_per_sec"] = promptTokensPerSec }
            if let ttftMs { d["ttft_ms"] = ttftMs }
            if let promptTokens { d["prompt_tokens"] = Double(promptTokens) }
            if let completionTokens { d["completion_tokens"] = Double(completionTokens) }
            if let lastRequestAt { d["last_request_at"] = LMStudioStreamMonitor.iso8601(from: lastRequestAt) }
            d["source"] = "lms-log-stream"
            return d
        }

        mutating func clearPerf() {
            activeModelID = nil
            inferenceActive = false
            inFlight = 0
            tokensPerSec = nil
            promptTokensPerSec = nil
            ttftMs = nil
            promptTokens = nil
            completionTokens = nil
            lastRequestAt = nil
            lastOutput = nil
        }
    }

    private var state = PerfState()
    private let lock = NSRecursiveLock()
    private var isRunning = false
    private var process: Process?
    private var pipe: Pipe?
    private var pipeReader: PipeLineReader?
    private var reconnectCount = 0
    private var reconnectTimer: DispatchSourceTimer?

    // MARK: - Subprocess management

    private func resolveLmsPath() -> String? {
        if let path = ProcessInfo.processInfo.environment["LMSTUDIO_LMS_PATH"],
           FileManager.default.fileExists(atPath: path) {
            return path
        }

        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        for dir in envPaths.split(separator: ":") {
            let candidate = String(dir) + "/lms"
            if FileManager.default.fileExists(atPath: candidate) { return candidate }
        }

        let fallback = NSString(string: "~/.lmstudio/bin/lms").expandingTildeInPath
        if FileManager.default.fileExists(atPath: fallback) { return fallback }

        Self.debugLog("ERROR: could not find lms binary")
        return nil
    }

    /// Caller must hold `lock`.
    private func spawnProcessLocked() {
        guard isRunning else { return }
        killExistingProcessLocked()
        reapOrphanedLmsStreams()

        guard let lmsPath = resolveLmsPath() else {
            isRunning = false
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lmsPath)
        process.arguments = Self.streamArguments

        let pipe = Pipe()
        process.standardOutput = pipe

        process.terminationHandler = { [weak self] proc in
            self?.handleProcessExit(proc: proc, status: proc.terminationStatus)
        }

        do {
            try process.run()
            pidTracker.record(pid: process.processIdentifier)
            Self.debugLog("spawned lms pid=\(process.processIdentifier)")
        } catch {
            Self.debugLog("ERROR spawning process: \(error)")
            isRunning = false
            return
        }

        self.process = process
        self.pipe = pipe

        let reader = PipeLineReader(file: pipe.fileHandleForReading)
        reader.onLine = { [weak self] line in
            guard !line.isEmpty else { return }
            self?.handleLine(line)
        }
        // Hermes prompts are huge NDJSON lines — mark Running as soon as we see
        // the input type in a partial buffer, before the line is complete.
        reader.onPartialInput = { [weak self] in
            self?.handlePartialInput()
        }
        reader.onEOF = { [weak self] in
            // Reader hit EOF; process terminationHandler also fires — reconnect is owned there.
            Self.debugLog("pipe reader EOF")
            self?.pipeReader = nil
        }
        self.pipeReader = reader
        reader.start()
    }

    private func killExistingProcessLocked() {
        pipeReader?.stop()
        pipeReader = nil
        if let process {
            let pid = process.processIdentifier
            process.terminationHandler = nil
            if process.isRunning {
                process.terminate()
            }
            if pid > 1 {
                pidTracker.clear(expectedPID: pid)
            }
        }
        self.process = nil
        self.pipe = nil
    }

    /// Reaps an orphaned `lms log stream` left by a previously crashed InferBar
    /// using PID-file tracking (verified by UID, start time, executable, and argv)
    /// so unrelated user terminals are never signaled.
    private func reapOrphanedLmsStreams() {
        if pidTracker.reapOrphanIfMatching() {
            Self.debugLog("reaped verified orphaned lms stream process via PID file")
        }
    }

    private func handleProcessExit(proc: Process, status: Int32) {
        lock.lock()
        defer { lock.unlock() }

        let exitedPID = proc.processIdentifier
        if exitedPID > 1 {
            pidTracker.clear(expectedPID: exitedPID)
        }
        guard proc === self.process else { return }

        Self.debugLog("lms exited status=\(status)")
        pipeReader?.stop()
        pipeReader = nil
        process = nil
        pipe = nil

        state.clearPerf()
        writeCacheLocked()

        guard isRunning else { return }
        scheduleReconnectLocked()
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
            self.spawnProcessLocked()
        }
        reconnectTimer = timer
        timer.resume()
    }

    // MARK: - NDJSON parsing & event handling

    func handleLine(_ line: String, now: Date = Date()) {
        guard let json = Self.parseEventJSON(line),
              let inner = json["data"] as? [String: Any] else {
            Self.debugLog("skip unparseable line (\(line.count) chars)")
            return
        }

        let eventType = inner["type"] as? String ?? ""
        let modelID = inner["modelIdentifier"] as? String

        switch eventType {
        case "llm.prediction.input":
            handleInput(modelID: modelID, now: now)
        case "llm.prediction.output":
            handleOutput(inner: inner, modelID: modelID, now: now)
        default:
            break
        }
    }

    /// Hermes/agent prompts often embed raw control chars or broken escapes in
    /// `input`/`output`, so full JSONSerialization fails. We only need type,
    /// model id, and stats — strip heavy string fields, then parse.
    static func parseEventJSON(_ line: String) -> [String: Any]? {
        if let data = line.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return json
        }

        let stripped = stripHeavyJSONStrings(line)
        if let data = stripped.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            debugLog("parsed after stripping heavy fields (\(line.count)→\(stripped.count) chars)")
            return json
        }

        if let skeleton = parseEventSkeleton(stripped) {
            debugLog("parsed via skeleton fallback (\(line.count) chars)")
            return skeleton
        }
        return nil
    }

    /// Blank `input` / `output` / `modelPath` string values (quote-aware).
    static func stripHeavyJSONStrings(_ line: String) -> String {
        var result = line
        for key in ["input", "output", "modelPath"] {
            result = blankJSONStringField(result, key: key)
        }
        return result
    }

    static func blankJSONStringField(_ json: String, key: String) -> String {
        let needle = "\"\(key)\""
        var searchStart = json.startIndex
        while let keyRange = json.range(of: needle, range: searchStart..<json.endIndex) {
            var i = keyRange.upperBound
            while i < json.endIndex, json[i].isWhitespace { i = json.index(after: i) }
            guard i < json.endIndex, json[i] == ":" else {
                searchStart = keyRange.upperBound
                continue
            }
            i = json.index(after: i)
            while i < json.endIndex, json[i].isWhitespace { i = json.index(after: i) }
            guard i < json.endIndex, json[i] == "\"" else {
                searchStart = keyRange.upperBound
                continue
            }

            let valueStart = i
            i = json.index(after: i)
            var escape = false
            while i < json.endIndex {
                let c = json[i]
                if escape {
                    escape = false
                    i = json.index(after: i)
                    continue
                }
                if c == "\\" {
                    escape = true
                    i = json.index(after: i)
                    continue
                }
                if c == "\"" {
                    let valueEnd = json.index(after: i)
                    return String(json[..<valueStart]) + "\"\"" + String(json[valueEnd...])
                }
                i = json.index(after: i)
            }
            return json
        }
        return json
    }

    /// Last-resort field scrape on a stripped line (no huge string payloads).
    static func parseEventSkeleton(_ line: String) -> [String: Any]? {
        func capture(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
            let range = NSRange(line.startIndex..., in: line)
            guard let match = re.firstMatch(in: line, range: range),
                  match.numberOfRanges > 1,
                  let r = Range(match.range(at: 1), in: line) else { return nil }
            return String(line[r])
        }

        guard let type = capture("\"type\"\\s*:\\s*\"(llm\\.prediction\\.(?:input|output))\"") else {
            return nil
        }
        var data: [String: Any] = ["type": type]
        if let modelID = capture("\"modelIdentifier\"\\s*:\\s*\"([^\"]+)\"" ) {
            data["modelIdentifier"] = modelID
        }
        if type == "llm.prediction.output" {
            var stats: [String: Any] = [:]
            if let tps = capture("\"tokensPerSecond\"\\s*:\\s*([0-9]+(?:\\.[0-9]+)?)"),
               let v = Double(tps) {
                stats["tokensPerSecond"] = v
            }
            if let ttft = capture("\"timeToFirstTokenSec\"\\s*:\\s*([0-9]+(?:\\.[0-9]+)?)"),
               let v = Double(ttft) {
                stats["timeToFirstTokenSec"] = v
            }
            if let pt = capture("\"promptTokensCount\"\\s*:\\s*([0-9]+)"),
               let v = Int(pt) {
                stats["promptTokensCount"] = v
            }
            if let ct = capture("\"predictedTokensCount\"\\s*:\\s*([0-9]+)"),
               let v = Int(ct) {
                stats["predictedTokensCount"] = v
            }
            if !stats.isEmpty { data["stats"] = stats }
        }
        return ["data": data]
    }

    /// Fired while a huge `llm.prediction.input` line is still buffering.
    /// Sets Running immediately without bumping in-flight (full input does that).
    func handlePartialInput(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        reconnectCount = 0
        let already = state.inferenceActive
        state.inferenceActive = true
        state.lastRequestAt = now
        // Clear stale rates so the UI doesn't look frozen on the previous turn.
        if !already {
            clearRatesLocked()
            Self.debugLog("partial input — marking inference active early")
        }
        writeCacheLocked()
    }

    private func clearRatesLocked() {
        state.tokensPerSec = nil
        state.promptTokensPerSec = nil
        state.ttftMs = nil
        state.promptTokens = nil
        state.completionTokens = nil
        state.lastOutput = nil
    }

    private func handleInput(modelID: String?, now: Date) {
        lock.lock(); defer { lock.unlock() }

        reconnectCount = 0
        state.inFlight += 1
        if let model = modelID, !model.isEmpty {
            state.activeModelID = model
        }
        state.inferenceActive = true
        state.lastRequestAt = now
        // New turn — don't keep previous Read/Write until this turn's output arrives.
        if state.inFlight == 1 {
            clearRatesLocked()
        }
        writeCacheLocked()
        Self.debugLog("input model=\(modelID ?? "?") inFlight=\(state.inFlight)")
    }

    private func handleOutput(inner: [String: Any], modelID: String?, now: Date) {
        lock.lock(); defer { lock.unlock() }

        reconnectCount = 0
        state.inFlight = max(0, state.inFlight - 1)

        if let model = modelID, !model.isEmpty {
            state.activeModelID = model
        }

        guard let stats = inner["stats"] as? [String: Any] else {
            state.inferenceActive = state.inFlight > 0
            state.lastRequestAt = now
            writeCacheLocked()
            Self.debugLog("output without stats model=\(modelID ?? "?")")
            return
        }

        if let tps = (stats["tokensPerSecond"] as? Double) ?? (stats["tokens_per_second"] as? Double) {
            state.tokensPerSec = tps
        }
        let ttftSec = (stats["timeToFirstTokenSec"] as? Double) ?? (stats["ttft_sec"] as? Double)
        if let ttftSec {
            state.ttftMs = ttftSec * 1000.0
        }
        if let pt = (stats["promptTokensCount"] as? Int)
            ?? (stats["promptTokensCount"] as? Double).map({ Int($0) })
            ?? (stats["prompt_tokens_count"] as? Int) {
            state.promptTokens = pt
        }
        if let ct = (stats["predictedTokensCount"] as? Int)
            ?? (stats["predictedTokensCount"] as? Double).map({ Int($0) })
            ?? (stats["completion_tokens"] as? Int) {
            state.completionTokens = ct
        }
        // Reading/prefill tok/s isn't a separate LMS field — estimate from prompt size / TTFT.
        if let pt = state.promptTokens, let ttftSec, ttftSec > 0.001 {
            state.promptTokensPerSec = Double(pt) / ttftSec
        } else {
            state.promptTokensPerSec = nil
        }

        if let totalTime = stats["totalTimeSec"] as? Double, totalTime > staleInflightTimeout {
            state.inFlight = 0
        }

        state.inferenceActive = state.inFlight > 0
        state.lastOutput = now
        state.lastRequestAt = now
        writeCacheLocked()

        let out = state.tokensPerSec.map { String(format: "%.1f", $0) } ?? "?"
        let read = state.promptTokensPerSec.map { String(format: "%.0f", $0) } ?? "?"
        Self.debugLog("output model=\(modelID ?? "?") read=\(read) out=\(out) inFlight=\(state.inFlight)")
    }
}

// MARK: - Pipe reader

/// Reads NDJSON lines from a pipe on a background queue.
///
/// LM Studio prompts can exceed the ~16 KiB pipe read size, and assistant text
/// can contain raw `0x0a` bytes inside JSON strings. This reader:
/// - Accumulates a raw `Data` buffer across partial reads (no UTF-8 drop)
/// - Only splits on unquoted `0x0a` (quote/escape aware at the byte level)
/// - Keeps reading until a complete line exists or the pipe hits EOF
final class PipeLineReader {
    private let file: FileHandle
    private var buffer = Data()
    private let queue = DispatchQueue(label: "com.inferbar.pipe-reader")
    private var stopped = false
    /// Only signal once per incomplete line so we don't spam the monitor.
    private var signaledPartialInput = false

    /// ASCII needle for `"type":"llm.prediction.input"` (no spaces — matches LM Studio NDJSON).
    private static let inputTypeNeedle = Data("\"type\":\"llm.prediction.input\"".utf8)

    var onLine: ((String) -> Void)?
    /// Called when a partial buffer contains an input event type (line not finished yet).
    var onPartialInput: (() -> Void)?
    var onEOF: (() -> Void)?

    init(file: FileHandle) {
        self.file = file
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            while !self.stopped {
                if let line = self.readNextLine() {
                    self.onLine?(line)
                } else {
                    break
                }
            }
            if !self.stopped {
                self.onEOF?()
            }
        }
    }

    func stop() {
        stopped = true
        try? file.close()
    }

    /// Blocks until a complete NDJSON line is available, or returns nil on EOF.
    private func readNextLine() -> String? {
        while !stopped {
            if let (line, consumed) = extractCompleteLine() {
                buffer.removeSubrange(0..<consumed)
                signaledPartialInput = false
                return line
            }

            let chunk = file.availableData
            if chunk.isEmpty {
                // True EOF — discard any incomplete trailing buffer.
                if !buffer.isEmpty {
                    LMStudioStreamMonitor.debugLog(
                        "EOF with \(buffer.count) leftover bytes (incomplete line discarded)"
                    )
                }
                return nil
            }
            buffer.append(chunk)
            maybeSignalPartialInput()
        }
        return nil
    }

    private func maybeSignalPartialInput() {
        guard !signaledPartialInput else { return }
        guard buffer.range(of: Self.inputTypeNeedle) != nil else { return }
        signaledPartialInput = true
        onPartialInput?()
    }

    /// Prefer an unquoted newline; also finish a top-level `{...}` when the closing
    /// brace arrives (LMS sometimes delays the trailing `\n` on huge Hermes events).
    private func extractCompleteLine() -> (String, Int)? {
        if let viaNewline = extractViaUnquotedNewline() { return viaNewline }
        return extractViaJSONObject()
    }

    private func extractViaUnquotedNewline() -> (String, Int)? {
        var inQuotes = false
        var escapeNext = false

        for i in 0..<buffer.count {
            let b = buffer[i]
            if escapeNext {
                escapeNext = false
                continue
            }
            if b == 0x5C && inQuotes {
                escapeNext = true
                continue
            }
            if b == 0x22 {
                inQuotes.toggle()
                continue
            }
            if b == 0x0A && !inQuotes {
                return sliceLine(endExclusive: i, consumed: i + 1)
            }
        }
        return nil
    }

    private func extractViaJSONObject() -> (String, Int)? {
        var inQuotes = false
        var escapeNext = false
        var depth = 0
        var started = false

        for i in 0..<buffer.count {
            let b = buffer[i]
            if escapeNext {
                escapeNext = false
                continue
            }
            if b == 0x5C && inQuotes {
                escapeNext = true
                continue
            }
            if b == 0x22 {
                inQuotes.toggle()
                continue
            }
            guard !inQuotes else { continue }
            if b == 0x7B { // {
                depth += 1
                started = true
            } else if b == 0x7D, started { // }
                depth -= 1
                if depth == 0 {
                    var consumed = i + 1
                    if consumed < buffer.count, buffer[consumed] == 0x0D {
                        consumed += 1
                    }
                    if consumed < buffer.count, buffer[consumed] == 0x0A {
                        consumed += 1
                    }
                    return sliceLine(endExclusive: i + 1, consumed: consumed)
                }
            }
        }
        return nil
    }

    private func sliceLine(endExclusive: Int, consumed: Int) -> (String, Int)? {
        let lineData = buffer.prefix(endExclusive)
        let line = String(data: lineData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (line, consumed)
    }
}
