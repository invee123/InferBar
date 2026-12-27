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
}
