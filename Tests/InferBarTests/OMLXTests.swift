import Foundation
import Testing
@testable import InferBarCore

// MARK: - Helpers

private func httpJSON(_ status: Int, _ obj: Any) -> HTTPResponseData {
    HTTPResponseData(statusCode: status, data: Data(jsonString(obj).utf8))
}

private func httpText(_ status: Int, _ text: String) -> HTTPResponseData {
    HTTPResponseData(statusCode: status, data: Data(text.utf8))
}

private let omlxHealth200 = httpJSON(200, [
    "status": "healthy",
    "default_model": "muse-glimmer-1.5-30b",
    "engine_pool": [
        "model_count": 3,
        "loaded_count": 1,
        "final_ceiling": 0,
        "current_model_memory": 24_264_573_859
    ],
    "pid": 91870
])

private let omlxHealth503 = httpJSON(503, [
    "status": "loading",
    "engine_pool": NSNull(),
    "pid": 91870
])

private let llamaServerHealth200 = httpJSON(200, ["status": "ok"])
private let llamaSwapHealth200 = httpText(200, "OK")

// MARK: - LLMServerProbe Tests

@Suite struct LLMServerProbeTests {

    @Test func distinguishesOMLXHealthFromLlamaSwapAndLlamaServer() {
        #expect(LLMServerProbe.isOMLXHealthResponse(omlxHealth200))
        #expect(LLMServerProbe.isOMLXHealthResponse(omlxHealth503))
        #expect(!LLMServerProbe.isOMLXHealthResponse(llamaSwapHealth200))
        #expect(!LLMServerProbe.isOMLXHealthResponse(llamaServerHealth200))
        #expect(!LLMServerProbe.isOMLXHealthResponse(httpText(404, "not found")))
    }

    @Test func parsesUpstreamURLFromCommandAndLsofAndProcessList() {
        #expect(
            LLMServerProbe.parseUpstreamURLFromCommand(
                "/opt/homebrew/bin/omlx serve --host 127.0.0.1 --port 10001 --headless"
            ) == "http://127.0.0.1:10001"
        )
        #expect(
            LLMServerProbe.parseUpstreamURLFromCommand(
                "omlx serve --host=0.0.0.0 --port=10002"
            ) == "http://127.0.0.1:10002"
        )
        #expect(LLMServerProbe.parseUpstreamURLFromCommand("omlx-server") == nil)

        let lsof = """
        p91870
        f4
        n127.0.0.1:10001
        f5
        n[::1]:10002
        f6
        n*:10003
        """
        #expect(
            LLMServerProbe.parseLsofListeningURLs(lsof)
                == ["http://127.0.0.1:10001", "http://[::1]:10002", "http://127.0.0.1:10003"]
        )

        let ps = """
          1085 /Users/grant/llama-swap/llama-swap -listen 127.0.0.1:8080
         91870 omlx-server
         91871 /opt/homebrew/bin/omlx serve --host 127.0.0.1 --port 10005
         99999 /usr/bin/python3 -m http.server 8000
        """
        let parsed = LLMServerProbe.parseOMLXProcessListing(ps)
        #expect(parsed.count == 2)
        #expect(parsed[0].pid == 91870 && parsed[0].portURL == nil)
        #expect(parsed[1].pid == 91871 && parsed[1].portURL == "http://127.0.0.1:10005")
    }

    @Test func detectsPortReuseWhenLlamaSwapSwapsOMLXToLlamaServer() {
        var healthCalls = 0
        var serveOMLX = true
        let probe = LLMServerProbe(
            httpGet: { url, _, _ in
                if url == "http://localhost:10001/health" {
                    healthCalls += 1
                    return serveOMLX ? omlxHealth200 : llamaServerHealth200
                }
                return nil
            },
            discoverOMLXProcesses: { [] }
        )

        #expect(probe.isOMLXHealthEndpoint(baseURL: "http://localhost:10001", contextKey: "glimmer|omlx"))
        // Same contextKey hits cache without re-polling /health.
        #expect(probe.isOMLXHealthEndpoint(baseURL: "http://localhost:10001", contextKey: "glimmer|omlx"))
        #expect(healthCalls == 1)

        // Port reused by llama-server with a new contextKey → re-probes immediately.
        serveOMLX = false
        #expect(!probe.isOMLXHealthEndpoint(baseURL: "http://localhost:10001", contextKey: "qwen4|llama-server"))
        #expect(healthCalls == 2)
    }
}

// MARK: - OMLXAuth Tests

@Suite struct OMLXAuthTests {

    @Test func prefersEnvKeyOverSettingsFileAndProtectsNonLoopback() throws {
        try withTempDirectory { dir in
            let settings = dir.appendingPathComponent("settings.json")
            try Data(jsonString(["auth": ["api_key": "file-secret-key"]]).utf8).write(to: settings)

            let fileAuth = OMLXAuth(
                environment: { [:] },
                bootstrapFileURL: dir.appendingPathComponent("missing-bootstrap"),
                defaultBaseDir: dir
            )
            #expect(fileAuth.headers(for: "http://127.0.0.1:10001")["Authorization"] == "Bearer file-secret-key")
            #expect(fileAuth.headers(for: "http://localhost:10001")["Authorization"] == "Bearer file-secret-key")
            // Local file secret must NEVER be transmitted to a non-loopback host.
            #expect(fileAuth.headers(for: "http://192.168.1.50:10001").isEmpty)

            let envAuth = OMLXAuth(
                environment: { ["OMLX_API_KEY": "env-secret-key"] },
                bootstrapFileURL: dir.appendingPathComponent("missing-bootstrap"),
                defaultBaseDir: dir
            )
            #expect(envAuth.headers(for: "http://127.0.0.1:10001")["Authorization"] == "Bearer env-secret-key")
            #expect(envAuth.headers(for: "http://192.168.1.50:10001")["Authorization"] == "Bearer env-secret-key")
        }
    }

    @Test func followsBootstrapFileAndReloadsRotatedKey() throws {
        try withTempDirectory { dir in
            let customBase = dir.appendingPathComponent("custom-omlx")
            try FileManager.default.createDirectory(at: customBase, withIntermediateDirectories: true)
            let bootstrap = dir.appendingPathComponent("base-path")
            try Data((customBase.path + "\n").utf8).write(to: bootstrap)

            let settings = customBase.appendingPathComponent("settings.json")
            try Data(jsonString(["auth": ["api_key": "key-v1"]]).utf8).write(to: settings)

            let auth = OMLXAuth(
                environment: { [:] },
                bootstrapFileURL: bootstrap,
                defaultBaseDir: dir.appendingPathComponent("unused")
            )
            #expect(auth.resolveAPIKey(for: "http://127.0.0.1:10001") == "key-v1")

            try Data(jsonString(["auth": ["api_key": "key-v2"]]).utf8).write(to: settings)
            #expect(auth.reloadIfChanged(for: "http://127.0.0.1:10001"))
            #expect(auth.resolveAPIKey(for: "http://127.0.0.1:10001") == "key-v2")
        }
    }
}

// MARK: - OMLXCollector & OMLXStateStore Tests

@Suite struct OMLXCollectorTests {

    private func makeCollector(
        cacheDir: URL,
        now: @escaping () -> Date = Date.init,
        env: [String: String] = [:],
        discoveredProcesses: @escaping () -> [String] = { [] },
        handler: @escaping (_ url: String, _ headers: [String: String]) -> HTTPResponseData?
    ) -> (OMLXCollector, OMLXStateStore) {
        let transport: SyncHTTPGet = { url, headers, _ in handler(url, headers) }
        let probe = LLMServerProbe(
            httpGet: transport,
            discoverOMLXProcesses: discoveredProcesses,
            now: now,
            runningCacheTTL: 0
        )
        let auth = OMLXAuth(
            environment: { env },
            bootstrapFileURL: cacheDir.appendingPathComponent("no-bootstrap"),
            defaultBaseDir: cacheDir
        )
        let store = OMLXStateStore(
            rateDisplayTTL: 1800,
            metadataTTL: 60,
            statsRefreshInterval: 10,
            adminCooldownInterval: 30,
            cacheDirectory: cacheDir
        )
        let collector = OMLXCollector(
            probe: probe,
            auth: auth,
            store: store,
            httpGet: transport,
            environment: { env },
            now: now
        )
        return (collector, store)
    }

    @Test func discoversOMLXViaLlamaSwapRunningAndReadsLiveGeneratingAndAliases() throws {
        try withTempDirectory { dir in
            var modelsStatusCalls = 0
            var statsCalls = 0
            let clock = Box(Date(timeIntervalSince1970: 1_700_000_000))

            let (collector, _) = makeCollector(cacheDir: dir, now: { clock.value }) { url, _ in
                switch url {
                case "http://127.0.0.1:8080/running":
                    return httpJSON(200, [
                        "running": [[
                            "model": "muse-glimmer-1.5-30b",
                            "state": "ready",
                            "cmd": "/opt/homebrew/bin/omlx serve --host 127.0.0.1 --port 10001 --headless",
                            "proxy": "http://localhost:10001",
                            "name": "Muse Glimmer 1.5 30B"
                        ]]
                    ])
                case "http://localhost:10001/health":
                    return omlxHealth200
                case "http://localhost:10001/v1/models/status":
                    modelsStatusCalls += 1
                    return httpJSON(200, [
                        "models": [[
                            "id": "muse-glimmer-1.5-30b",
                            "model_alias": "glimmer",
                            "additional_aliases": ["muse-glimmer"],
                            "model_type": "vlm",
                            "loaded": true,
                            "is_loading": false,
                            "actual_size": 22_222_962_432,
                            "estimated_size": 19_576_061_724
                        ]]
                    ])
                case "http://localhost:10001/admin/api/activity":
                    return httpJSON(200, [
                        "active_models": [
                            "models": [[
                                "id": "muse-glimmer-1.5-30b",
                                "estimated_size": 19_576_061_724,
                                "actual_size": 22_222_962_432,
                                "pinned": false,
                                "is_loading": false,
                                "active_requests": 1,
                                "waiting_requests": 0,
                                "idle_seconds": 0.0,
                                "prefilling": [[
                                    "request_id": "req-1",
                                    "processed": 2048,
                                    "total": 4096,
                                    "speed": 512.4
                                ]],
                                "generating": [[
                                    "request_id": "req-2",
                                    "generated_tokens": 120,
                                    "prompt_tokens": 350,
                                    "tokens_per_second": 78.64
                                ]],
                                "activities": []
                            ]],
                            "model_memory_used": 22_986_900_448,
                            "model_memory_max": 51_539_607_552,
                            "memory_pressure": [
                                "enabled": true,
                                "pressure_level": "soft"
                            ],
                            "total_active_requests": 2,
                            "total_waiting_requests": 1
                        ]
                    ])
                default:
                    if url.contains("/admin/api/stats") { statsCalls += 1 }
                    return nil
                }
            }

            let m1 = try #require(collector.sample())
            #expect(m1["backend"]?.string == "omlx")
            #expect(m1["active_model_id"]?.string == "muse-glimmer-1.5-30b")
            #expect(m1["display_name"]?.string == "glimmer")
            #expect(m1["inference_active"]?.bool == true)
            #expect(m1["inference_phase"]?.string == "generating")
            #expect(m1["tokens_per_sec"]?.double == 78.6)
            #expect(m1["prompt_tokens_per_sec"]?.double == 512.4)
            #expect(m1["model_memory_bytes"]?.double == 22_222_962_432)
            #expect(m1["memory_used_bytes"]?.double == 22_986_900_448)
            #expect(m1["memory_max_bytes"]?.double == 51_539_607_552)
            #expect(m1["memory_pressure"]?.string == "soft")
            #expect(m1["in_flight_requests"]?.double == 2)
            #expect(m1["waiting_requests"]?.double == 1)
            #expect(m1["source"]?.string == "omlx-activity")
            #expect(statsCalls == 0)

            // Second tick 1s later reuses cached /v1/models/status.
            clock.value = clock.value.addingTimeInterval(1)
            _ = try #require(collector.sample())
            #expect(modelsStatusCalls == 1)
        }
    }

    @Test func fallsBackToProcessDiscoveryWhenRunningOmitsProxyAndCmd() throws {
        try withTempDirectory { dir in
            let (collector, _) = makeCollector(
                cacheDir: dir,
                discoveredProcesses: { ["http://127.0.0.1:10007"] }
            ) { url, _ in
                switch url {
                case "http://127.0.0.1:8080/running":
                    return httpJSON(200, ["running": [["model": "swift-qwen4-35b-a3b", "state": "ready"]]])
                case "http://127.0.0.1:10007/health":
                    return omlxHealth200
                case "http://127.0.0.1:10007/v1/models/status":
                    return httpJSON(200, ["models": [["id": "swift-qwen4-35b-a3b", "loaded": true]]])
                case "http://127.0.0.1:10007/admin/api/activity":
                    return httpJSON(200, [
                        "active_models": [
                            "models": [[
                                "id": "swift-qwen4-35b-a3b",
                                "actual_size": 24_000_000_000,
                                "is_loading": false,
                                "active_requests": 0,
                                "waiting_requests": 0,
                                "idle_seconds": 12.0,
                                "prefilling": [],
                                "generating": [],
                                "activities": []
                            ]],
                            "model_memory_used": 24_500_000_000,
                            "model_memory_max": 0,
                            "total_active_requests": 0,
                            "total_waiting_requests": 0
                        ]
                    ])
                case "http://127.0.0.1:10007/admin/api/stats?model=swift-qwen4-35b-a3b&scope=session":
                    return httpJSON(200, [
                        "total_requests": 2,
                        "avg_prefill_tps": 640.2,
                        "avg_generation_tps": 80.5,
                        "total_prompt_tokens": 500,
                        "total_completion_tokens": 200,
                        "uptime_seconds": 100.0
                    ])
                default:
                    return nil
                }
            }

            let m = try #require(collector.sample())
            #expect(m["active_model_id"]?.string == "swift-qwen4-35b-a3b")
            #expect(m["inference_phase"]?.string == "idle")
            #expect(m["tokens_per_sec"]?.double == 80.5)
            #expect(m["prompt_tokens_per_sec"]?.double == 640.2)
            #expect(m["memory_used_bytes"]?.double == 24_500_000_000)
            #expect(m["memory_max_bytes"] == nil) // omitted when 0 (--memory-guard off)
            #expect(m["source"]?.string == "omlx-stats-avg")
        }
    }

    @Test func preservesLiveRatesOnIdleBackfillsMissingPrefillAndRefreshesAfterUnobservedTurn() throws {
        try withTempDirectory { dir in
            let clock = Box(Date(timeIntervalSince1970: 1_700_000_000))
            var isGenerating = true
            var sessionRequests = 0
            var sessionGenTPS = 40.0
            var sessionPrefillTPS = 310.0

            let (collector, store) = makeCollector(
                cacheDir: dir,
                now: { clock.value },
                env: ["OMLX_URL": "http://127.0.0.1:10001"]
            ) { url, _ in
                switch url {
                case "http://127.0.0.1:10001/health":
                    return omlxHealth200
                case "http://127.0.0.1:10001/v1/models/status":
                    return httpJSON(200, ["models": [["id": "muse-glimmer-1.5-30b", "loaded": true]]])
                case "http://127.0.0.1:10001/admin/api/activity":
                    return httpJSON(200, [
                        "active_models": [
                            "models": [[
                                "id": "muse-glimmer-1.5-30b",
                                "actual_size": 22_000_000_000,
                                "is_loading": false,
                                "active_requests": isGenerating ? 1 : 0,
                                "waiting_requests": 0,
                                "idle_seconds": isGenerating ? 0.0 : 2.0,
                                "prefilling": [],
                                "generating": isGenerating ? [[
                                    "request_id": "r1",
                                    "generated_tokens": 50,
                                    "prompt_tokens": 100,
                                    "tokens_per_second": 55.4
                                ]] : [],
                                "activities": []
                            ]],
                            "model_memory_used": 22_500_000_000,
                            "model_memory_max": 0,
                            "total_active_requests": isGenerating ? 1 : 0,
                            "total_waiting_requests": 0
                        ]
                    ])
                case "http://127.0.0.1:10001/admin/api/stats?model=muse-glimmer-1.5-30b&scope=session":
                    return httpJSON(200, [
                        "total_requests": sessionRequests,
                        "avg_prefill_tps": sessionPrefillTPS,
                        "avg_generation_tps": sessionGenTPS,
                        "uptime_seconds": 200.0
                    ])
                default:
                    return nil
                }
            }

            // Live generation without catching a prefill chunk.
            let live = try #require(collector.sample())
            #expect(live["inference_active"]?.bool == true)
            #expect(live["tokens_per_sec"]?.double == 55.4)
            #expect(live["prompt_tokens_per_sec"] == nil)

            // Turn finishes: keep live decode 55.4, backfill missed prefill 310.0 from session stats.
            isGenerating = false
            sessionRequests = 1
            clock.value = clock.value.addingTimeInterval(2)
            let afterTurn = try #require(collector.sample())
            #expect(afterTurn["inference_active"]?.bool == false)
            #expect(afterTurn["tokens_per_sec"]?.double == 55.4)
            #expect(afterTurn["prompt_tokens_per_sec"]?.double == 310.0)
            #expect(afterTurn["source"]?.string == "omlx-activity")

            // Unobserved request completes while popover was closed (15s later, total_requests 1 -> 2).
            sessionRequests = 2
            sessionGenTPS = 48.2
            sessionPrefillTPS = 420.0
            clock.value = clock.value.addingTimeInterval(15)
            let afterUnobserved = try #require(collector.sample())
            #expect(afterUnobserved["tokens_per_sec"]?.double == 48.2)
            #expect(afterUnobserved["prompt_tokens_per_sec"]?.double == 420.0)
            #expect(afterUnobserved["source"]?.string == "omlx-stats-avg")

            // stop() persists idle state to omlx_stats.json.
            store.stop()
            let cached = try #require(
                OMLXStateStore.readCache(from: dir.appendingPathComponent("omlx_stats.json"), now: clock.value)
            )
            #expect(cached["inference_active"]?.bool == false)
            #expect(cached["tokens_per_sec"]?.double == 48.2)
        }
    }

    @Test func neverPollsAdminStatsWhenNoModelIsLoaded() throws {
        try withTempDirectory { dir in
            var statsCalls = 0
            let (collector, _) = makeCollector(
                cacheDir: dir,
                env: ["OMLX_URL": "http://127.0.0.1:10001"]
            ) { url, _ in
                if url.contains("/admin/api/stats") { statsCalls += 1 }
                switch url {
                case "http://127.0.0.1:10001/health":
                    return omlxHealth200
                case "http://127.0.0.1:10001/admin/api/activity":
                    return httpJSON(200, [
                        "active_models": [
                            "models": [],
                            "model_memory_used": 0,
                            "model_memory_max": 0,
                            "total_active_requests": 0,
                            "total_waiting_requests": 0
                        ]
                    ])
                default:
                    return nil
                }
            }

            let m = try #require(collector.sample())
            #expect(m["online"]?.bool == true)
            #expect(m["loaded_model_ids"] == nil)
            #expect(m["inference_phase"]?.string == "idle")
            #expect(statsCalls == 0)
        }
    }

    @Test func degradesToAPIStatusWhenAdminReturns401() throws {
        try withTempDirectory { dir in
            var activityCalls = 0
            let clock = Box(Date(timeIntervalSince1970: 1_700_000_000))
            let (collector, _) = makeCollector(
                cacheDir: dir,
                now: { clock.value },
                env: ["OMLX_URL": "http://127.0.0.1:10001"]
            ) { url, _ in
                switch url {
                case "http://127.0.0.1:10001/health":
                    return omlxHealth200
                case "http://127.0.0.1:10001/admin/api/activity":
                    activityCalls += 1
                    return httpJSON(401, ["detail": "Admin authentication required"])
                case "http://127.0.0.1:10001/api/status":
                    return httpJSON(200, [
                        "status": "ok",
                        "version": "0.8.9",
                        "models_loaded": 1,
                        "models_loading": 0,
                        "loaded_models": ["muse-glimmer-1.5-30b"],
                        "total_requests": 3,
                        "active_requests": 1,
                        "waiting_requests": 0,
                        "avg_prefill_tps": 220.0,
                        "avg_generation_tps": 41.5,
                        "model_memory_used": 21_474_836_480,
                        "model_memory_max": 0
                    ])
                case "http://127.0.0.1:10001/v1/models/status":
                    return httpJSON(200, [
                        "models": [[
                            "id": "muse-glimmer-1.5-30b",
                            "model_alias": "glimmer",
                            "loaded": true,
                            "is_loading": false,
                            "actual_size": 21_000_000_000
                        ]]
                    ])
                default:
                    return nil
                }
            }

            let m1 = try #require(collector.sample())
            #expect(m1["source"]?.string == "omlx-status")
            #expect(m1["display_name"]?.string == "glimmer")
            #expect(m1["inference_active"]?.bool == true)
            #expect(m1["tokens_per_sec"]?.double == 41.5)
            #expect(m1["prompt_tokens_per_sec"]?.double == 220.0)
            #expect(m1["memory_used_bytes"]?.double == 21_474_836_480)
            #expect(activityCalls == 1)

            // Cooldown prevents repeating 401 on the next 1s tick.
            clock.value = clock.value.addingTimeInterval(1)
            _ = try #require(collector.sample())
            #expect(activityCalls == 1)
        }
    }

    @Test func returnsNilWhenLlamaSwapServesLlamaCppOrIsIdle() throws {
        try withTempDirectory { dir in
            var runningPayload: [[String: Any]] = [[
                "model": "qwen4-35b-a3b-uncensored",
                "state": "ready",
                "cmd": "/Users/grant/llama-cpp-b12986/llama-b12986/llama-server --port 10001",
                "proxy": "http://localhost:10001"
            ]]
            let (collector, _) = makeCollector(cacheDir: dir) { url, _ in
                switch url {
                case "http://127.0.0.1:8080/running":
                    return httpJSON(200, ["running": runningPayload])
                case "http://localhost:10001/health":
                    return llamaServerHealth200
                default:
                    return nil
                }
            }

            #expect(collector.sample() == nil)

            runningPayload = []
            #expect(collector.sample() == nil)
        }
    }

    @Test func selectsActiveThenMostRecentlyUsedNonEmbeddingModel() {
        let embed = OMLXStateStore.ActivityModel(
            id: "nomic-embed", isLoading: false, loadingElapsedSeconds: nil, loadingRemainingSeconds: nil,
            actualSize: 500_000_000, estimatedSize: 500_000_000, pinned: true,
            activeRequests: 0, waitingRequests: 0, idleSeconds: 1.0, ttlRemainingSeconds: nil,
            prefillingRequestIDs: [], prefillSpeedTPS: nil, generatingRequestIDs: [], generateSpeedTPS: nil,
            generatedTokens: nil, promptTokens: nil, hasActivities: false
        )
        let llmOld = OMLXStateStore.ActivityModel(
            id: "muse-glimmer-1.5-30b", isLoading: false, loadingElapsedSeconds: nil, loadingRemainingSeconds: nil,
            actualSize: 22_000_000_000, estimatedSize: 20_000_000_000, pinned: false,
            activeRequests: 0, waitingRequests: 0, idleSeconds: 120.0, ttlRemainingSeconds: 480.0,
            prefillingRequestIDs: [], prefillSpeedTPS: nil, generatingRequestIDs: [], generateSpeedTPS: nil,
            generatedTokens: nil, promptTokens: nil, hasActivities: false
        )
        let llmRecent = OMLXStateStore.ActivityModel(
            id: "swift-qwen4-35b-a3b", isLoading: false, loadingElapsedSeconds: nil, loadingRemainingSeconds: nil,
            actualSize: 24_000_000_000, estimatedSize: 24_000_000_000, pinned: false,
            activeRequests: 0, waitingRequests: 0, idleSeconds: 15.0, ttlRemainingSeconds: 585.0,
            prefillingRequestIDs: [], prefillSpeedTPS: nil, generatingRequestIDs: [], generateSpeedTPS: nil,
            generatedTokens: nil, promptTokens: nil, hasActivities: false
        )
        let meta: [String: OMLXStateStore.ModelMetadata] = [
            "nomic-embed": .init(id: "nomic-embed", modelAlias: nil, additionalAliases: [], modelType: "embedding", actualSize: nil, estimatedSize: nil, isLoading: false, loaded: true),
            "muse-glimmer-1.5-30b": .init(id: "muse-glimmer-1.5-30b", modelAlias: nil, additionalAliases: [], modelType: "vlm", actualSize: nil, estimatedSize: nil, isLoading: false, loaded: true),
            "swift-qwen4-35b-a3b": .init(id: "swift-qwen4-35b-a3b", modelAlias: nil, additionalAliases: [], modelType: "vlm", actualSize: nil, estimatedSize: nil, isLoading: false, loaded: true)
        ]

        let picked = OMLXCollector.selectPrimaryModel(from: [embed, llmOld, llmRecent], metadata: meta, preferredModelID: nil)
        #expect(picked.id == "swift-qwen4-35b-a3b")
    }
}
