import AppKit
import Testing
@testable import InferBarCore

@Suite @MainActor struct PopoverContentTests {

    private let snapshot: [String: Value] = [
        "cpu": .obj(["utilization_pct": .num(12)]),
        "memory": .obj(["total_bytes": .num(16e9), "used_bytes": .num(8e9)])
    ]

    /// The popover's stacked sections; the last one is the footer.
    private func sections(_ controller: PopoverContentViewController) throws -> [NSView] {
        try #require(controller.view.subviews.first as? NSStackView).arrangedSubviews
    }

    private func labels(in view: NSView) -> [String] {
        if view.isHidden { return [] }
        if let field = view as? NSTextField { return [field.stringValue] }
        return view.subviews.flatMap { labels(in: $0) }
    }

    @Test func theFirstUpdateFillsTheTiles() throws {
        let controller = PopoverContentViewController()
        controller.update(snapshot: snapshot)
        #expect(labels(in: controller.view).contains("CPU"))
    }

    @Test func oldReadingsAreBlankedUntilFreshOnesArrive() throws {
        let controller = PopoverContentViewController()
        controller.update(snapshot: snapshot, isStale: true)
        let readouts = try sections(controller).dropLast()
        #expect(readouts.allSatisfy { $0.alphaValue == 0 })
        #expect(try sections(controller).last?.alphaValue == 1) // Quit stays usable
        let staleSize = controller.preferredContentSize

        controller.update(snapshot: snapshot)
        #expect(try sections(controller).allSatisfy { $0.alphaValue == 1 })
        #expect(controller.preferredContentSize == staleSize)
    }

    @Test func displaysOMLXGeneratingRatesAndMemory() {
        let controller = PopoverContentViewController()
        var snap = snapshot
        snap["omlx"] = .obj([
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx"),
            "active_model_id": .str("muse-glimmer-1.5-30b"),
            "display_name": .str("muse-glimmer-1.5-30b"),
            "loaded_model_ids": .arr([.str("muse-glimmer-1.5-30b")]),
            "inference_active": .bool(true),
            "inference_phase": .str("generating"),
            "prompt_tokens_per_sec": .num(612.0),
            "tokens_per_sec": .num(54.2),
            "memory_used_bytes": .num(22_986_900_448) // 21.4 GB
        ])
        controller.update(snapshot: snap)
        let text = labels(in: controller.view)
        #expect(text.contains("muse-glimmer-1.5-30b"))
        #expect(text.contains("Generating"))
        #expect(text.contains("Read 612 · Write 54.2 tok/s"))
        #expect(text.contains("21.4 GB"))
    }

    @Test func displaysOMLXPrefillingAndMemoryCeiling() {
        let controller = PopoverContentViewController()
        var snap = snapshot
        snap["omlx"] = .obj([
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx"),
            "active_model_id": .str("swift-qwen4-35b-a3b"),
            "display_name": .str("swift-qwen4-35b-a3b"),
            "loaded_model_ids": .arr([.str("swift-qwen4-35b-a3b"), .str("muse-glimmer-1.5-30b")]),
            "inference_active": .bool(true),
            "inference_phase": .str("prefilling"),
            "prompt_tokens_per_sec": .num(980.0),
            "memory_used_bytes": .num(22_986_900_448),
            "memory_max_bytes": .num(51_539_607_552) // 48 GB
        ])
        controller.update(snapshot: snap)
        let text = labels(in: controller.view)
        #expect(text.contains("swift-qwen4-35b-a3b (+1)"))
        #expect(text.contains("Prefilling"))
        #expect(text.contains("Read 980 · Write N/A tok/s"))
        #expect(text.contains("21.4 / 48 GB"))
    }

    @Test func displaysIdleModelAndEmptyLlamaSwapIdle() {
        let controller = PopoverContentViewController()
        var snap = snapshot
        snap["omlx"] = .obj([
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("omlx"),
            "active_model_id": .str("muse-glimmer-1.5-30b"),
            "display_name": .str("muse-glimmer-1.5-30b"),
            "loaded_model_ids": .arr([.str("muse-glimmer-1.5-30b")]),
            "inference_active": .bool(false),
            "inference_phase": .str("idle"),
            "prompt_tokens_per_sec": .num(86.5),
            "tokens_per_sec": .num(17.7),
            "memory_used_bytes": .num(22_986_900_448)
        ])
        controller.update(snapshot: snap)
        var text = labels(in: controller.view)
        #expect(text.contains("muse-glimmer-1.5-30b"))
        #expect(text.contains("Idle"))
        #expect(text.contains("Read 86 · Write 17.7 tok/s"))
        #expect(text.contains("21.4 GB"))

        var emptySnap = snapshot
        emptySnap["llamacpp"] = .obj([
            "online": .bool(true),
            "server_up": .bool(true),
            "backend": .str("llama-swap")
        ])
        controller.update(snapshot: emptySnap)
        text = labels(in: controller.view)
        #expect(text.contains("None loaded"))
        #expect(text.contains("Idle"))
    }
}
