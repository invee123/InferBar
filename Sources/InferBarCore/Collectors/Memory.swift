import Foundation
import Darwin

/// RAM usage, compression, swap, and memory pressure from host_statistics64 + sysctl.
public final class MemoryCollector: Collector {
    public let name = "memory"
    public let interval: TimeInterval = 1.0

    private struct CounterSample {
        let swapins: UInt64
        let swapouts: UInt64
        let compressions: UInt64
        let decompressions: UInt64
        let time: Date
    }

    private var prev: CounterSample?

    public init() {}

    public func sample() -> Metrics? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let now = Date()
        let page = UInt64(getpagesize())
        func bytes(_ pages: UInt64) -> Double { Double(pages &* page) }

        let freePages = UInt64(stats.free_count)
        let inactivePages = UInt64(stats.inactive_count)
        let wiredPages = UInt64(stats.wire_count)
        let compressedPages = UInt64(stats.compressor_page_count)
        let purgeablePages = UInt64(stats.purgeable_count)
        let internalPages = UInt64(stats.internal_page_count)
        let externalPages = UInt64(stats.external_page_count)
        let appPages = internalPages >= purgeablePages ? internalPages - purgeablePages : 0
        let cachedPages = externalPages &+ purgeablePages
        let uncompressedPages = stats.total_uncompressed_pages_in_compressor

        var m: Metrics = [:]
        if let total = sysctlU64("hw.memsize") { m["total_bytes"] = .num(Double(total)) }
        // Activity Monitor formula: Memory Used = App Memory + Wired + Compressed.
        m["used_bytes"] = .num(bytes(appPages &+ wiredPages &+ compressedPages))
        m["free_bytes"] = .num(bytes(freePages))
        m["available_bytes"] = .num(bytes(freePages &+ inactivePages))
        m["app_bytes"] = .num(bytes(appPages))
        m["wired_bytes"] = .num(bytes(wiredPages))
        m["cached_bytes"] = .num(bytes(cachedPages))
        m["purgeable_bytes"] = .num(bytes(purgeablePages))
        m["compressed_bytes"] = .num(bytes(compressedPages))
        m["uncompressed_in_compressor_bytes"] = .num(bytes(uncompressedPages))
        if compressedPages > 0, uncompressedPages > 0 {
            m["compression_ratio"] = .num(rounded(Double(uncompressedPages) / Double(compressedPages)))
        }

        // Cumulative paging / compressor counters since boot.
        m["swap_in_pages"] = .num(Double(stats.swapins))
        m["swap_out_pages"] = .num(Double(stats.swapouts))
        m["compress_pages"] = .num(Double(stats.compressions))
        m["decompress_pages"] = .num(Double(stats.decompressions))

        // Live rates from deltas between priming pass and current pass.
        if let prev {
            let dt = now.timeIntervalSince(prev.time)
            if dt > 0 {
                if stats.swapins >= prev.swapins {
                    m["swap_in_bytes_per_s"] = .num(rounded(bytes(stats.swapins - prev.swapins) / dt))
                }
                if stats.swapouts >= prev.swapouts {
                    m["swap_out_bytes_per_s"] = .num(rounded(bytes(stats.swapouts - prev.swapouts) / dt))
                }
                if stats.compressions >= prev.compressions {
                    m["compress_bytes_per_s"] = .num(rounded(bytes(stats.compressions - prev.compressions) / dt))
                }
                if stats.decompressions >= prev.decompressions {
                    m["decompress_bytes_per_s"] = .num(rounded(bytes(stats.decompressions - prev.decompressions) / dt))
                }
            }
        }
        prev = CounterSample(
            swapins: stats.swapins,
            swapouts: stats.swapouts,
            compressions: stats.compressions,
            decompressions: stats.decompressions,
            time: now
        )

        // Swap file usage.
        var su = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &su, &size, nil, 0) == 0 {
            m["swap_total_bytes"] = .num(Double(su.xsu_total))
            m["swap_used_bytes"] = .num(Double(su.xsu_used))
            m["swap_free_bytes"] = .num(Double(su.xsu_avail))
            m["swap_encrypted"] = .bool(su.xsu_encrypted != 0)
        }

        // macOS VM memory pressure (1 = normal, 2 = warning, 4 = critical).
        if let level = sysctlU32("kern.memorystatus_vm_pressure_level") {
            m["pressure_level"] = .num(Double(level))
            let label: String
            switch level {
            case 1: label = "normal"
            case 2: label = "warning"
            case 4: label = "critical"
            default: label = "unknown"
            }
            m["pressure_name"] = .str(label)
        }
        if let levelPct = sysctlU32("kern.memorystatus_level") {
            m["memorystatus_level_pct"] = .num(Double(levelPct))
        }

        return m
    }
}
