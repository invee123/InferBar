import Foundation
import IOKit

/// Low-risk GPU module for M1: core count + system-memory stats from the
/// AGXAccelerator registry entry (what nvtop shows).
/// TODO(M2+): utilization % and power W need IOReport subscriptions plus CLPC
/// channel-table mapping (see spike/reference/macmon-sources.rs) — high risk,
/// deferred; macmon remains the source of truth for those.
public final class GPUCollector: Collector {
    public let name = "gpu"
    public let interval: TimeInterval = 1.0

    public init() {}

    public func sample() -> Metrics? {
        var m: Metrics = [:]
        guard let match = IOServiceMatching("AGXAccelerator") else { return nil }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        while true {
            let service = IOIteratorNext(iter)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            // Single-property reads only: copying all of the accelerator's
            // properties takes milliseconds (macmon sources.rs note).
            if let cf = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
               let cores = cf as? NSNumber {
                m["gpu_cores"] = .num(cores.doubleValue)
            }

            if let cf = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
               let stats = cf as? [String: Any] {
                // Bytes of system memory the GPU has allocated / in use.
                if let alloc = (stats["Alloc system memory"] as? NSNumber)?.uint64Value { m["gpu_mem_alloc_bytes"] = .num(Double(alloc)) }
                if let inUse = (stats["In use system memory"] as? NSNumber)?.uint64Value { m["gpu_mem_in_use_bytes"] = .num(Double(inUse)) }
            }
        }
        return m.isEmpty ? nil : m
    }
}
