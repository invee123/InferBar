import Foundation

// MARK: - HTTPTransport

struct HTTPResponseData: Equatable {
    let statusCode: Int
    let data: Data
}

/// Injectable synchronous GET transport so collectors and probes stay 100% offline in unit tests.
typealias SyncHTTPGet = (_ urlString: String, _ headers: [String: String], _ timeout: TimeInterval) -> HTTPResponseData?

func defaultSyncHTTPGet(
    urlString: String,
    headers: [String: String] = [:],
    timeout: TimeInterval
) -> HTTPResponseData? {
    guard let url = URL(string: urlString) else { return nil }
    var req = URLRequest(url: url)
    req.timeoutInterval = timeout
    req.cachePolicy = .reloadIgnoringLocalCacheData
    for (k, v) in headers {
        req.setValue(v, forHTTPHeaderField: k)
    }

    let sem = DispatchSemaphore(value: 0)
    var out: HTTPResponseData?
    let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
        if let http = resp as? HTTPURLResponse {
            out = HTTPResponseData(statusCode: http.statusCode, data: data ?? Data())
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

// MARK: - Shared llama-swap /running snapshot & backend detection

enum DetectedServerKind: Equatable {
    case omlx
    case llamaSwap
    case llamaServer
    case offline
}

struct LlamaSwapRunningEntry: Equatable {
    let model: String
    let state: String?
    let proxy: String?
    let cmd: String?
    let name: String?
}

struct LlamaSwapRunningResult: Equatable {
    enum Outcome: Equatable {
        case running([LlamaSwapRunningEntry])
        case notFound
        case unavailable
    }

    let outcome: Outcome
}

/// Shared URL-keyed backend fingerprinter and short-TTL `/running` cache so
/// `OMLXCollector` and `LlamaCppCollector` coordinate cleanly on `:8080`
/// (and dynamic llama-swap upstream ports) without redundant HTTP hits or
/// misidentifying oMLX as a standalone `llama-server`.
final class LLMServerProbe {

    static let shared = LLMServerProbe()

    private struct CachedKind {
        let kind: DetectedServerKind
        let contextKey: String
        let fetchedAt: Date
    }

    private struct CachedRunning {
        let result: LlamaSwapRunningResult
        let fetchedAt: Date
    }

    private struct CachedProcessDiscovery {
        let urls: [String]
        let fetchedAt: Date
    }

    private let lock = NSLock()
    private var kindCache: [String: CachedKind] = [:]
    private var runningCache: [String: CachedRunning] = [:]
    private var processCache: CachedProcessDiscovery?

    private let httpGet: SyncHTTPGet
    private let discoverOMLXProcesses: () -> [String]
    private let now: () -> Date
    private let activeKindTTL: TimeInterval
    private let offlineKindTTL: TimeInterval
    private let runningCacheTTL: TimeInterval
    private let processDiscoveryTTL: TimeInterval

    init(
        httpGet: @escaping SyncHTTPGet = defaultSyncHTTPGet,
        discoverOMLXProcesses: @escaping () -> [String] = LLMServerProbe.defaultDiscoverOMLXProcesses,
        now: @escaping () -> Date = Date.init,
        activeKindTTL: TimeInterval = 5.0,
        offlineKindTTL: TimeInterval = 1.5,
        runningCacheTTL: TimeInterval = 0.45,
        processDiscoveryTTL: TimeInterval = 5.0
    ) {
        self.httpGet = httpGet
        self.discoverOMLXProcesses = discoverOMLXProcesses
        self.now = now
        self.activeKindTTL = activeKindTTL
        self.offlineKindTTL = offlineKindTTL
        self.runningCacheTTL = runningCacheTTL
        self.processDiscoveryTTL = processDiscoveryTTL
    }

    static func normalizeBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func isLoopbackURL(_ urlString: String) -> Bool {
        guard let host = URL(string: urlString)?.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    /// Detects whether `baseURL` is oMLX (`GET /health` JSON fingerprint),
    /// llama-swap (`GET /running` 200), standalone `llama-server`, or offline.
    ///
    /// Pass `contextKey` (e.g. llama-swap's `model|cmd`) when probing a dynamic
    /// upstream port that llama-swap may reuse across different engines.
    func detect(baseURL rawURL: String, contextKey: String = "") -> DetectedServerKind {
        let base = Self.normalizeBaseURL(rawURL)
        guard !base.isEmpty else { return .offline }

        let current = now()
        lock.lock()
        if let cached = kindCache[base], cached.contextKey == contextKey {
            let ttl = cached.kind == .offline ? offlineKindTTL : activeKindTTL
            if current.timeIntervalSince(cached.fetchedAt) < ttl {
                lock.unlock()
                return cached.kind
            }
        }
        lock.unlock()

        let detected = probeUncached(baseURL: base)

        lock.lock()
        kindCache[base] = CachedKind(kind: detected, contextKey: contextKey, fetchedAt: now())
        lock.unlock()
        return detected
    }

    /// Confirms whether a specific upstream URL responds as oMLX on `GET /health`.
    func isOMLXHealthEndpoint(baseURL rawURL: String, contextKey: String = "") -> Bool {
        let base = Self.normalizeBaseURL(rawURL)
        guard !base.isEmpty else { return false }

        let current = now()
        lock.lock()
        if let cached = kindCache[base], cached.contextKey == contextKey {
            let ttl = cached.kind == .offline ? offlineKindTTL : activeKindTTL
            if current.timeIntervalSince(cached.fetchedAt) < ttl {
                lock.unlock()
                return cached.kind == .omlx
            }
        }
        lock.unlock()

        guard let resp = httpGet(base + "/health", [:], 1.0) else {
            lock.lock()
            kindCache[base] = CachedKind(kind: .offline, contextKey: contextKey, fetchedAt: now())
            lock.unlock()
            return false
        }

        let kind: DetectedServerKind = Self.isOMLXHealthResponse(resp) ? .omlx : .llamaServer
        lock.lock()
        kindCache[base] = CachedKind(kind: kind, contextKey: contextKey, fetchedAt: now())
        lock.unlock()
        return kind == .omlx
    }

    func invalidate(baseURL rawURL: String) {
        let base = Self.normalizeBaseURL(rawURL)
        lock.lock()
        kindCache.removeValue(forKey: base)
        runningCache.removeValue(forKey: base)
        lock.unlock()
    }

    func resetForTesting() {
        lock.lock()
        kindCache.removeAll()
        runningCache.removeAll()
        processCache = nil
        lock.unlock()
    }

    /// Fetches llama-swap `GET /running` with a tiny sub-second cache so both
    /// `OMLXCollector` and `LlamaCppCollector` share a single HTTP request per tick.
    func fetchLlamaSwapRunning(baseURL rawURL: String, timeout: TimeInterval = 1.5) -> LlamaSwapRunningResult {
        let base = Self.normalizeBaseURL(rawURL)
        guard !base.isEmpty else { return LlamaSwapRunningResult(outcome: .unavailable) }

        let current = now()
        lock.lock()
        if let cached = runningCache[base],
           current.timeIntervalSince(cached.fetchedAt) < runningCacheTTL {
            lock.unlock()
            return cached.result
        }
        lock.unlock()

        let result: LlamaSwapRunningResult
        if let resp = httpGet(base + "/running", [:], timeout) {
            if resp.statusCode == 200,
               let entries = Self.parseRunningEntries(resp.data) {
                result = LlamaSwapRunningResult(outcome: .running(entries))
            } else if resp.statusCode == 404 {
                result = LlamaSwapRunningResult(outcome: .notFound)
            } else {
                result = LlamaSwapRunningResult(outcome: .unavailable)
            }
        } else {
            result = LlamaSwapRunningResult(outcome: .unavailable)
        }

        lock.lock()
        runningCache[base] = CachedRunning(result: result, fetchedAt: now())
        lock.unlock()
        return result
    }

    /// Extracts candidate upstream URLs from a llama-swap `/running` entry:
    /// 1. `entry.proxy` (e.g. `"http://localhost:10001"`),
    /// 2. `--host` / `--port` flags parsed from `entry.cmd`,
    /// 3. fallback scan of running `omlx-server` processes (`ps`/`lsof`) when
    ///    `proxy`/`cmd` don't provide a port.
    func candidateUpstreamURLs(for entry: LlamaSwapRunningEntry) -> [String] {
        var candidates: [String] = []
        if let proxy = entry.proxy {
            let clean = Self.normalizeBaseURL(proxy)
            if !clean.isEmpty {
                candidates.append(clean)
            }
        }
        if let cmd = entry.cmd, let parsed = Self.parseUpstreamURLFromCommand(cmd) {
            if !candidates.contains(parsed) {
                candidates.append(parsed)
            }
        }
        if candidates.isEmpty {
            for discovered in discoveredOMLXProcessURLs() where !candidates.contains(discovered) {
                candidates.append(discovered)
            }
        }
        return candidates
    }

    /// Returns running `omlx-server` listening URLs via process inspection, throttled by `processDiscoveryTTL`.
    func discoveredOMLXProcessURLs() -> [String] {
        let current = now()
        lock.lock()
        if let cached = processCache,
           current.timeIntervalSince(cached.fetchedAt) < processDiscoveryTTL {
            lock.unlock()
            return cached.urls
        }
        lock.unlock()

        let urls = discoverOMLXProcesses()
        lock.lock()
        processCache = CachedProcessDiscovery(urls: urls, fetchedAt: now())
        lock.unlock()
        return urls
    }

    // MARK: - Pure parsers (internal for unit tests)

    /// oMLX 0.8.9 `GET /health` returns HTTP 200 (`status: "healthy"`) or HTTP 503
    /// (`status: "loading"` during pinned preload) with a JSON body containing
    /// `"engine_pool"` (may be null) and numeric `"pid"`.
    /// llama-swap returns plain text `"OK"`; standalone `llama-server` returns
    /// `{"status":"ok"}` without `"engine_pool"` or `"pid"`.
    static func isOMLXHealthResponse(_ resp: HTTPResponseData) -> Bool {
        guard resp.statusCode == 200 || resp.statusCode == 503,
              let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
            return false
        }
        if obj.keys.contains("engine_pool") {
            return true
        }
        if let status = obj["status"] as? String,
           (status == "healthy" || status == "loading"),
           obj["pid"] is NSNumber {
            return true
        }
        return false
    }

    /// Heuristic for recognizing an oMLX command while llama-swap reports `state == "starting"`
    /// before oMLX has bound its listening port.
    static func looksLikeOMLXCommand(_ cmd: String?) -> Bool {
        guard let cmd, !cmd.isEmpty else { return false }
        let tokens = cmd.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first else { return false }
        let execName = URL(fileURLWithPath: first).lastPathComponent.lowercased()
        if execName == "omlx" || execName == "omlx-cli" || execName == "omlx-server" {
            return true
        }
        return tokens.contains { token in
            token == "omlx.cli" || token.hasSuffix("/omlx") || token.hasSuffix("/omlx-cli")
        }
    }

    static func parseRunningEntries(_ data: Data) -> [LlamaSwapRunningEntry]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let running = root["running"] as? [[String: Any]] else {
            return nil
        }
        return running.compactMap { entry in
            guard let model = entry["model"] as? String, !model.isEmpty else { return nil }
            let state = (entry["state"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let proxy = (entry["proxy"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let cmd = (entry["cmd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return LlamaSwapRunningEntry(model: model, state: state, proxy: proxy, cmd: cmd, name: name)
        }
    }

    /// Parses `--host` and `--port` from a command string such as
    /// `/opt/homebrew/bin/omlx serve --host 127.0.0.1 --port 10001 ...`.
    static func parseUpstreamURLFromCommand(_ cmd: String) -> String? {
        let tokens = cmd.split(whereSeparator: \.isWhitespace).map(String.init)
        var host = "127.0.0.1"
        var port: Int?

        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--port", i + 1 < tokens.count {
                port = Int(tokens[i + 1])
                i += 2
                continue
            } else if tok.hasPrefix("--port=") {
                port = Int(String(tok.dropFirst("--port=".count)))
            } else if tok == "--host", i + 1 < tokens.count {
                let candidate = tokens[i + 1]
                if !candidate.isEmpty { host = candidate }
                i += 2
                continue
            } else if tok.hasPrefix("--host=") {
                let candidate = String(tok.dropFirst("--host=".count))
                if !candidate.isEmpty { host = candidate }
            }
            i += 1
        }

        guard let port, port > 0, port <= 65535 else { return nil }
        if host == "0.0.0.0" || host == "::" || host == "*" {
            host = "127.0.0.1"
        }
        if host.contains(":"), !host.hasPrefix("[") {
            host = "[\(host)]"
        }
        return "http://\(host):\(port)"
    }

    /// Parses `lsof -Fn` output lines (`n127.0.0.1:10001`, `n[::1]:10001`, `n*:10001`)
    /// into normalized `http://...` URLs.
    static func parseLsofListeningURLs(_ output: String) -> [String] {
        var urls: [String] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard rawLine.hasPrefix("n") else { continue }
            let endpoint = String(rawLine.dropFirst())
            guard let colonIdx = endpoint.lastIndex(of: ":") else { continue }
            let portStr = String(endpoint[endpoint.index(after: colonIdx)...])
            guard let port = Int(portStr), port > 0, port <= 65535 else { continue }
            var host = String(endpoint[..<colonIdx])
            if host.isEmpty || host == "*" || host == "0.0.0.0" || host == "[::]" || host == "::" {
                host = "127.0.0.1"
            }
            let url = "http://\(host):\(port)"
            if !urls.contains(url) {
                urls.append(url)
            }
        }
        return urls
    }

    /// Parses `ps -axo pid=,args=` output for `omlx-server` or `omlx serve` processes.
    static func parseOMLXProcessListing(_ output: String) -> [(pid: Int, portURL: String?)] {
        var matches: [(pid: Int, portURL: String?)] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let spaceIdx = line.firstIndex(where: \.isWhitespace) else { continue }
            guard let pid = Int(line[..<spaceIdx]), pid > 1 else { continue }
            let args = line[spaceIdx...].trimmingCharacters(in: .whitespaces)
            let isOMLXServer = args == "omlx-server"
                || args.hasPrefix("omlx-server ")
                || (looksLikeOMLXCommand(args) && args.contains("serve"))
            guard isOMLXServer else { continue }
            matches.append((pid: pid, portURL: parseUpstreamURLFromCommand(args)))
        }
        return matches
    }

    // MARK: - Private probing & process fallback

    private func probeUncached(baseURL base: String) -> DetectedServerKind {
        guard let healthResp = httpGet(base + "/health", [:], 1.0) else {
            return .offline
        }
        if Self.isOMLXHealthResponse(healthResp) {
            return .omlx
        }

        if let runResp = httpGet(base + "/running", [:], 1.0) {
            if runResp.statusCode == 200, Self.parseRunningEntries(runResp.data) != nil {
                return .llamaSwap
            }
            if runResp.statusCode == 404 {
                return .llamaServer
            }
        }
        return .offline
    }

    /// Finds listening URLs for any running `omlx-server` process via `ps` + `lsof`.
    static func defaultDiscoverOMLXProcesses() -> [String] {
        guard let psOut = runShortCommand("/bin/ps", arguments: ["-axo", "pid=,args="]) else {
            return []
        }
        let procs = parseOMLXProcessListing(psOut)
        guard !procs.isEmpty else { return [] }

        var urls: [String] = []
        var pidsNeedingLsof: [Int] = []
        for proc in procs {
            if let u = proc.portURL {
                if !urls.contains(u) { urls.append(u) }
            } else {
                pidsNeedingLsof.append(proc.pid)
            }
        }

        if !pidsNeedingLsof.isEmpty {
            let pidArg = pidsNeedingLsof.map(String.init).joined(separator: ",")
            if let lsofOut = runShortCommand(
                "/usr/sbin/lsof",
                arguments: ["-a", "-p", pidArg, "-iTCP", "-sTCP:LISTEN", "-n", "-P", "-Fn"]
            ) {
                for u in parseLsofListeningURLs(lsofOut) where !urls.contains(u) {
                    urls.append(u)
                }
            }
        }
        return urls
    }

    private static func runShortCommand(_ path: String, arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 || !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
