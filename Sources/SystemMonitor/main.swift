import Foundation

// SystemMonitor M1 data-layer CLI.
// Usage: SystemMonitor snapshot --json
// Two-pass sampling ~0.5 s apart so delta collectors (cpu/disk/network/
// processes) report real rates; emits one JSON object {timestamp, <module>:
// metrics}. Modules that fail to sample are omitted (plan §5 degradation).

setvbuf(stdout, nil, 2 /* _IOLBF */, 0) // don't lose output on crash

let args = Array(CommandLine.arguments.dropFirst())
guard args.first == "snapshot", args.contains("--json") else {
    FileHandle.standardError.write("usage: SystemMonitor snapshot --json\n".data(using: .utf8)!)
    exit(2)
}

let collectors: [Collector] = [
    CPUCollector(), MemoryCollector(), DiskCollector(), NetworkCollector(),
    BatteryCollector(), ProcessesCollector(), GPUCollector(), SMCCollector(), LMStudioCollector()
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
