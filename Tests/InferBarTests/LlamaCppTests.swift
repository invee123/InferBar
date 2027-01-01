import Foundation
import Testing
@testable import InferBarCore

@Suite struct LlamaCppStreamMonitorTests {

    /// A monitor whose activity endpoint returns `entries` and never touches the network.
    private func withMonitor(
        activity entries: [[String: Any]] = [],
        _ body: (LlamaCppStreamMonitor, URL) throws -> Void
    ) throws {
        try withTempDirectory { dir in
            let payload = Data(jsonString(["data": entries]).utf8)
            let monitor = LlamaCppStreamMonitor(
                rateDisplayTTL: 1800,
                staleInflightTimeout: 180,
                cacheDirectory: dir,
                activityLoader: { request, completion in
                    completion(payload, HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
                    ))
                }
            )
            try body(monitor, dir.appendingPathComponent("llamacpp_stats.json"))
        }
    }

    private func sse(_ type: String, _ data: Any) -> String {
        // llama-swap double-encodes the event body as a JSON string.
        "data: " + jsonString(["type": type, "data": jsonString(data)])
    }

    private func slot(task: Int = 1, prompt: Int, decoded: Int) -> [[String: Any]] {
        [[
            "is_processing": true,
            "id_task": task,
            "n_prompt_tokens_processed": prompt,
            "next_token": [["n_decoded": decoded]]
        ]]
    }

    @Test func drainsCompleteSSELinesAndKeepsTheTail() {
        var buffer = Data("data: a\r\n\ndata: b".utf8)
        #expect(LlamaCppStreamMonitor.drainLines(from: &buffer) == ["data: a", ""])
        buffer.append(Data("c\n".utf8))
        #expect(LlamaCppStreamMonitor.drainLines(from: &buffer) == ["data: bc"])
        #expect(buffer.isEmpty)
    }

    @Test func modelStatusAndInflightEventsDriveTheState() throws {
        try withMonitor { monitor, _ in
            monitor.handleSSELine(sse("modelStatus", [["id": "q", "name": "Qwen", "state": "ready"]]))
            #expect(monitor.displayName(for: "q") == "Qwen")

            monitor.handleSSELine(sse("inflight", ["operation": "upsert", "request": ["id": "1", "model": "q"]]))
            var snap = try #require(monitor.snapshotPerf())
            #expect(snap["inference_active"]?.bool == true)
            #expect(snap["active_model_id"]?.string == "q")

            monitor.handleSSELine(sse("inflight", ["operation": "remove", "id": "1"]))
            snap = try #require(monitor.snapshotPerf())
            #expect(snap["inference_active"]?.bool == false)
        }
    }

    @Test func activityEventsSupplyTheRates() throws {
        let entry: [String: Any] = [
            "resp_status_code": 200,
            "model": "q",
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "duration_ms": 1500,
            "tokens": ["tokens_per_second": 30.04, "prompt_per_second": 612.0, "output_tokens": 45]
        ]
        try withMonitor(activity: [entry]) { monitor, _ in
            monitor.handleSSELine("data: {\"type\":\"activity\"}")
            let snap = try #require(monitor.snapshotPerf())
            #expect(snap["tokens_per_sec"]?.double == 30)
            #expect(snap["prompt_tokens_per_sec"]?.double == 612)
            #expect(snap["completion_tokens"]?.double == 45)

            // Rates belong to "q"; hide them once a different model is loaded.
            let other = monitor.snapshotPerf(loadedModels: ["other"])
            #expect(other?["tokens_per_sec"] == nil)
        }
    }

    @Test func derivesPromptAndDecodeRatesFromSlotSamples() throws {
        try withMonitor { monitor, _ in
            let start = Date()
            monitor.applySlots(slot(prompt: 100, decoded: 0), modelID: "q", now: start)
            monitor.applySlots(slot(prompt: 600, decoded: 0), modelID: "q", now: start.addingTimeInterval(1))
            var snap = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(1)))
            #expect(snap["prompt_tokens_per_sec"]?.double == 500)
            #expect(snap["tokens_per_sec"] == nil)

            // Decode starts at the previous sample: 40 tokens over 2 s.
            monitor.applySlots(slot(prompt: 600, decoded: 40), modelID: "q", now: start.addingTimeInterval(3))
            snap = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(3)))
            #expect(snap["tokens_per_sec"]?.double == 20)
            #expect(snap["completion_tokens"]?.double == 40)
        }
    }

    @Test func aNewSlotTaskRestartsTheRateWindow() throws {
        try withMonitor { monitor, _ in
            let start = Date()
            monitor.applySlots(slot(task: 1, prompt: 10, decoded: 10), modelID: "q", now: start)
            monitor.applySlots(slot(task: 2, prompt: 10, decoded: 500), modelID: "q", now: start.addingTimeInterval(1))
            let snap = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(1)))
            #expect(snap["tokens_per_sec"] == nil)
        }
    }

    @Test func expiresStuckRequestsAndThenTheRates() throws {
        try withMonitor { monitor, _ in
            let start = Date()
            monitor.applySlots(slot(prompt: 1, decoded: 0), modelID: "q", now: start)
            let stuck = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(181)))
            #expect(stuck["inference_active"]?.bool == false)
            #expect(monitor.snapshotPerf(now: start.addingTimeInterval(1801)) == nil)
        }
    }

    private let idleSlots: [[String: Any]] = [["is_processing": false, "id_task": 1]]

    @Test func idleSlotsEndTheTurnOnAStandaloneServer() throws {
        try withMonitor { monitor, _ in
            let start = Date()
            monitor.applySlots(slot(prompt: 100, decoded: 5), modelID: "q", now: start)
            monitor.applySlots(idleSlots, modelID: "q", now: start.addingTimeInterval(1))
            let snap = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(1)))
            #expect(snap["inference_active"]?.bool == false)
            #expect(snap["in_flight_requests"]?.double == 0)
        }
    }

    @Test func aOneShotRunClearsTheRunningFlagAnEarlierRunCached() throws {
        try withMonitor { monitor, cache in
            monitor.applySlots(slot(prompt: 100, decoded: 5), modelID: "q", now: Date())
            // The next `snapshot --json` run: empty memory, same cache.
            let next = LlamaCppStreamMonitor(cacheDirectory: cache.deletingLastPathComponent())
            next.applySlots(idleSlots, modelID: "q", now: Date())
            #expect(next.snapshotPerf()?["inference_active"]?.bool == false)
            #expect(LlamaCppStreamMonitor.readCache(from: cache)?["inference_active"]?.bool == false)
        }
    }

    @Test func idleSlotsDoNotOverrideLlamaSwapsInflightEvents() throws {
        try withMonitor { monitor, _ in
            monitor.handleSSELine(sse("inflight", ["operation": "upsert", "request": ["id": "1", "model": "q"]]))
            monitor.applySlots(idleSlots, modelID: "q", now: Date())
            #expect(monitor.snapshotPerf()?["inference_active"]?.bool == true)
        }
    }

    @Test func stopPersistsAnIdleState() throws {
        try withMonitor { monitor, cache in
            monitor.applySlots(slot(prompt: 1, decoded: 0), modelID: "q", now: Date())
            monitor.stop()
            let cached = try #require(LlamaCppStreamMonitor.readCache(from: cache))
            #expect(cached["inference_active"]?.bool == false)
            #expect(cached["in_flight_requests"]?.double == 0)
        }
    }
}

@Suite struct PrometheusParsingTests {

    @Test func readsLlamaServerMetrics() {
        let text = """
        # HELP llamacpp:predicted_tokens_seconds Average generation throughput
        llamacpp:predicted_tokens_seconds 31.26
        llamacpp:prompt_tokens_seconds{model="a b}"} 250.04 1700000000000
        llamacpp:requests_processing 2
        """
        let m = LlamaCppCollector.parsePrometheusMetrics(text)
        #expect(m["tokens_per_sec"]?.double == 31.3)
        #expect(m["prompt_tokens_per_sec"]?.double == 250)
        #expect(m["inference_active"]?.bool == true)
        #expect(m["in_flight_requests"]?.double == 2)
        #expect(m["source"]?.string == "llama-server-metrics")
    }

    @Test func handlesCRLFAndIgnoresLookalikeNames() {
        let text = "llamacpp:predicted_tokens_seconds_total 9\r\nllamacpp:requests_processing 0\r\n"
        let m = LlamaCppCollector.parsePrometheusMetrics(text)
        #expect(m["tokens_per_sec"] == nil)
        #expect(m["inference_active"]?.bool == false)
    }

    @Test(arguments: ["", "llamacpp:requests_processing NaN", "llamacpp:requests_processing{a=\"", "other 1"])
    func producesNothingForUnusableInput(_ text: String) {
        #expect(LlamaCppCollector.parsePrometheusMetrics(text).isEmpty)
    }
}

@Suite struct LlamaCppFallbackIsolationTests {

    private func httpJSON(_ status: Int, _ obj: Any) -> HTTPResponseData {
        HTTPResponseData(statusCode: status, data: Data(jsonString(obj).utf8))
    }

    @Test func yieldsToOMLXWhenLlamaSwapActiveUpstreamIsOMLX() throws {
        try withTempDirectory { dir in
            var hitSlots = false
            let transport: SyncHTTPGet = { url, _, _ in
                if url.hasSuffix("/slots") { hitSlots = true }
                switch url {
                case "http://127.0.0.1:8080/running":
                    return httpJSON(200, [
                        "running": [[
                            "model": "muse-glimmer-1.5-30b",
                            "state": "ready",
                            "cmd": "/opt/homebrew/bin/omlx serve --host 127.0.0.1 --port 10001",
                            "proxy": "http://localhost:10001"
                        ]]
                    ])
                case "http://localhost:10001/health":
                    return httpJSON(200, [
                        "status": "healthy",
                        "engine_pool": ["model_count": 3, "loaded_count": 1],
                        "pid": 91870
                    ])
                default:
                    return nil
                }
            }

            let probe = LLMServerProbe(httpGet: transport, discoverOMLXProcesses: { [] }, runningCacheTTL: 0)
            let monitor = LlamaCppStreamMonitor(cacheDirectory: dir)
            let collector = LlamaCppCollector(
                enableStreamMonitor: false,
                probe: probe,
                httpGet: transport,
                baseURLProvider: { "http://127.0.0.1:8080" },
                streamMonitor: monitor
            )

            #expect(collector.sample() == nil)
            #expect(!hitSlots)
        }
    }

    @Test func servesLlamaSwapIdleAndLlamaCppModelsNormally() throws {
        try withTempDirectory { dir in
            var running: [[String: Any]] = []
            let transport: SyncHTTPGet = { url, _, _ in
                switch url {
                case "http://127.0.0.1:8080/running":
                    return httpJSON(200, ["running": running])
                case "http://localhost:10001/health":
                    return httpJSON(200, ["status": "ok"])
                default:
                    return nil
                }
            }

            let probe = LLMServerProbe(httpGet: transport, discoverOMLXProcesses: { [] }, runningCacheTTL: 0)
            let monitor = LlamaCppStreamMonitor(cacheDirectory: dir)
            let collector = LlamaCppCollector(
                enableStreamMonitor: false,
                probe: probe,
                httpGet: transport,
                baseURLProvider: { "http://127.0.0.1:8080" },
                streamMonitor: monitor
            )

            // Idle llama-swap (no model loaded) still reports online so UI shows "None loaded · Idle".
            let idle = try #require(collector.sample())
            #expect(idle["online"]?.bool == true)
            #expect(idle["backend"]?.string == "llama-swap")
            #expect(idle["loaded_model_ids"] == nil)

            // llama.cpp model behind llama-swap is reported normally.
            running = [[
                "model": "qwen4-35b-a3b-uncensored",
                "state": "ready",
                "cmd": "/Users/grant/llama-cpp-b12986/llama-b12986/llama-server --port 10001",
                "proxy": "http://localhost:10001",
                "name": "Qwen4 35B A3B Abliterated"
            ]]
            let active = try #require(collector.sample())
            #expect(active["backend"]?.string == "llama-swap")
            #expect(active["loaded_model_ids"] == .arr([.str("qwen4-35b-a3b-uncensored")]))
            #expect(active["display_name"]?.string == "Qwen4 35B A3B Abliterated")
        }
    }

    @Test func neverMisidentifiesDirectOMLXAsStandaloneLlamaServer() throws {
        try withTempDirectory { dir in
            let transport: SyncHTTPGet = { url, _, _ in
                switch url {
                case "http://127.0.0.1:8080/running":
                    return httpJSON(404, ["detail": "Not Found"])
                case "http://127.0.0.1:8080/health":
                    return httpJSON(200, [
                        "status": "healthy",
                        "engine_pool": ["model_count": 3, "loaded_count": 0],
                        "pid": 12345
                    ])
                case "http://127.0.0.1:8080/v1/models":
                    return httpJSON(200, [
                        "data": [["id": "muse-glimmer-1.5-30b", "owned_by": "omlx"]]
                    ])
                default:
                    return nil
                }
            }

            let probe = LLMServerProbe(httpGet: transport, discoverOMLXProcesses: { [] }, runningCacheTTL: 0)
            let monitor = LlamaCppStreamMonitor(cacheDirectory: dir)
            let collector = LlamaCppCollector(
                enableStreamMonitor: false,
                probe: probe,
                httpGet: transport,
                baseURLProvider: { "http://127.0.0.1:8080" },
                streamMonitor: monitor
            )

            #expect(collector.sample() == nil)
        }
    }
}
