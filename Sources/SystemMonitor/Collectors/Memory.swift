import Foundation
import Darwin

/// RAM usage from host_statistics64, plus swap via sysctl vm.swapusage.
final class MemoryCollector: Collector {
    let name = "memory"
    let interval: TimeInterval = 1.0

    func sample() -> Metrics? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let page = UInt64(getpagesize())
        func bytes(_ pages: UInt64) -> Double { Double(pages * page) }
        var m: Metrics = [:]
        if let total = sysctlU64("hw.memsize") { m["total_bytes"] = .num(Double(total)) }
        m["used_bytes"] = .num(bytes(UInt64(stats.active_count) &+ UInt64(stats.wire_count) &+ UInt64(stats.compressor_page_count)))
        m["free_bytes"] = .num(bytes(UInt64(stats.free_count)))
        // "available" ~ what apps can still use (Activity Monitor's complement of Memory Used).
        m["available_bytes"] = .num(bytes(UInt64(stats.free_count) &+ UInt64(stats.inactive_count)))
        m["wired_bytes"] = .num(bytes(UInt64(stats.wire_count)))
        m["compressed_bytes"] = .num(bytes(UInt64(stats.compressor_page_count)))

        var su = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &su, &size, nil, 0) == 0 {
            m["swap_total_bytes"] = .num(Double(su.xsu_total))
            m["swap_used_bytes"] = .num(Double(su.xsu_used))
        }
        return m
    }
}
