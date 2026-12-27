import Foundation
import Testing
@testable import InferBarCore

@Suite struct LMStudioStreamMonitorTests {

    private func input(model: String = "qwen") -> String {
        jsonString(["data": ["type": "llm.prediction.input", "modelIdentifier": model, "input": "hi"]])
    }

    private func output(model: String = "qwen") -> String {
        jsonString(["data": [
            "type": "llm.prediction.output",
            "modelIdentifier": model,
            "stats": [
                "tokensPerSecond": 42.26,
                "timeToFirstTokenSec": 2.0,
                "promptTokensCount": 1000,
                "predictedTokensCount": 50
            ] as [String: Any]
        ] as [String: Any]])
    }

    private func withMonitor(_ body: (LMStudioStreamMonitor, URL) throws -> Void) throws {
        try withTempDirectory { dir in
            let monitor = LMStudioStreamMonitor(
                statsTTL: 120, rateDisplayTTL: 1800, staleInflightTimeout: 180,
                cacheDirectory: dir
            )
            try body(monitor, dir.appendingPathComponent("lmstudio_stats.json"))
        }
    }

    // MARK: - JSON recovery

    @Test func blanksOnlyTheHeavyStringValues() {
        let line = #"{"type":"input", "input" : "a \"quoted\" } value","modelPath":"/m","n":1}"#
        #expect(LMStudioStreamMonitor.stripHeavyJSONStrings(line)
                == #"{"type":"input", "input" : "","modelPath":"","n":1}"#)
    }

    @Test func parsesEventsWithRawControlCharacters() throws {
        let line = "{\"data\":{\"type\":\"llm.prediction.input\",\"modelIdentifier\":\"m\",\"input\":\"a\u{01}\nb\"}}"
        let json = try #require(LMStudioStreamMonitor.parseEventJSON(line))
        let data = try #require(json["data"] as? [String: Any])
        #expect(data["type"] as? String == "llm.prediction.input")
        #expect(data["modelIdentifier"] as? String == "m")
    }

    @Test func fallsBackToFieldScrapingForBrokenQuoting() throws {
        let line = #"{"data":{"type":"llm.prediction.output","modelIdentifier":"m","output":"say "hi" now","stats":{"tokensPerSecond":12.5,"timeToFirstTokenSec":0.5,"promptTokensCount":10,"predictedTokensCount":3}}}"#
        let json = try #require(LMStudioStreamMonitor.parseEventJSON(line))
        let data = try #require(json["data"] as? [String: Any])
        let stats = try #require(data["stats"] as? [String: Any])
        #expect(data["modelIdentifier"] as? String == "m")
        #expect(stats["tokensPerSecond"] as? Double == 12.5)
        #expect(stats["predictedTokensCount"] as? Int == 3)
    }

    @Test func rejectsUnrelatedLines() {
        #expect(LMStudioStreamMonitor.parseEventJSON("Streaming logs from LM Studio") == nil)
    }

    // MARK: - State, TTLs and cache

    @Test func tracksATurnFromInputToOutput() throws {
        try withMonitor { monitor, cache in
            let start = Date()
            monitor.handleLine(input(), now: start)
            var snap = try #require(monitor.snapshotPerf(now: start))
            #expect(snap["inference_active"]?.bool == true)
            #expect(snap["tokens_per_sec"] == nil)

            monitor.handleLine(output(), now: start.addingTimeInterval(3))
            snap = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(4)))
            #expect(snap["inference_active"]?.bool == false)
            #expect(snap["tokens_per_sec"]?.double == 42.3)
            #expect(snap["prompt_tokens_per_sec"]?.double == 500)
            #expect(snap["ttft_ms"]?.double == 2000)
            #expect(snap["completion_tokens"]?.double == 50)
            #expect(FileManager.default.fileExists(atPath: cache.path))
        }
    }

    @Test func expiresStuckRequestsAndThenTheRates() throws {
        try withMonitor { monitor, _ in
            let start = Date()
            monitor.handleLine(input(), now: start)
            let stuck = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(181)))
            #expect(stuck["inference_active"]?.bool == false)
            #expect(stuck["in_flight_requests"]?.double == 0)
            #expect(monitor.snapshotPerf(now: start.addingTimeInterval(1801)) == nil)
        }
    }

    @Test func cacheSurvivesARelaunchUntilItsTTL() throws {
        try withMonitor { monitor, cache in
            let start = Date()
            monitor.handleLine(input(), now: start)
            monitor.handleLine(output(), now: start)

            let fresh = LMStudioStreamMonitor.readCache(from: cache, ttl: 120, now: start.addingTimeInterval(60))
            #expect(fresh?["tokens_per_sec"]?.double == 42.3)
            #expect(LMStudioStreamMonitor.readCache(from: cache, ttl: 120, now: start.addingTimeInterval(121)) == nil)

            let relaunched = LMStudioStreamMonitor(cacheDirectory: cache.deletingLastPathComponent())
            #expect(relaunched.snapshotPerf(now: start)?["active_model_id"]?.string == "qwen")
        }
    }

    @Test func partialInputMarksRunningAndClearsOldRates() throws {
        try withMonitor { monitor, _ in
            let start = Date()
            monitor.handleLine(input(), now: start)
            monitor.handleLine(output(), now: start)
            monitor.handlePartialInput(now: start.addingTimeInterval(1))
            let snap = try #require(monitor.snapshotPerf(now: start.addingTimeInterval(1)))
            #expect(snap["inference_active"]?.bool == true)
            #expect(snap["tokens_per_sec"] == nil)
        }
    }

    @Test func stopPersistsAnIdleState() throws {
        try withMonitor { monitor, cache in
            monitor.handleLine(input())
            monitor.stop()
            let cached = try #require(LMStudioStreamMonitor.readCache(from: cache))
            #expect(cached["inference_active"]?.bool == false)
            #expect(cached["in_flight_requests"]?.double == 0)
        }
    }
}
