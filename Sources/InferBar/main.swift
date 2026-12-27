import AppKit
import Foundation
import InferBarCore

// InferBar — native menu-bar widget for Apple Silicon & local LLM monitoring.
// CLI usage (xbar / manual):  InferBar snapshot --json
// GUI:                        InferBar                  → status item + popover

setvbuf(stdout, nil, 2 /* _IOLBF */, 0) // don't lose output on crash

let args = Array(CommandLine.arguments.dropFirst())

if args.first == "snapshot", args.contains("--json") {
    // ── CLI mode (M1): two-pass snapshot → JSON ────────────────────────
    let collectors: [Collector] = [
        CPUCollector(), MemoryCollector(), DiskCollector(), NetworkCollector(),
        BatteryCollector(), ProcessesCollector(), GPUCollector(), SMCCollector(),
        LMStudioCollector(), LlamaCppCollector()
    ]

    // Pass 1 primes delta state (and SMC key enumeration); pass 2 is the real sample.
    for c in collectors { _ = c.sample() }
    Thread.sleep(forTimeInterval: 0.5)

    var snapshot: [String: Value] = ["timestamp": .str(Date().ISO8601Format())]
    for c in collectors {
        if let m = c.sample() { snapshot[c.name] = .obj(m) }
    }

    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? enc.encode(snapshot), let json = String(data: data, encoding: .utf8) else { exit(1) }
    print(json)
} else {
    // ── GUI mode (M2): native status item + popover ────────────────────
    // Create a single-shot application instance — this app has no window, only
    // the status bar item. No main menu needed (accessory activation policy).
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
