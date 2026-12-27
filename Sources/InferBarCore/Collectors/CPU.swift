import Foundation
import Darwin

/// CPU utilization from host_processor_info tick deltas, plus core topology
/// and load averages. First sample primes the delta state (utilization 0).
public final class CPUCollector: Collector {
    public let name = "cpu"
    public let interval: TimeInterval = 1.0

    private var prevTicks: [[UInt32]] = []

    public init() {}

    public func sample() -> Metrics? {
        guard let ticks = readTicks() else { return nil }
        defer { prevTicks = ticks }

        var m: Metrics = [:]
        m["logical_cpus"] = .num(Double(ticks.count))
        if let perf = sysctlU32("hw.perflevel0.physicalcpu") { m["perf_cores"] = .num(Double(perf)) }
        if let eff = sysctlU32("hw.perflevel1.physicalcpu") { m["eff_cores"] = .num(Double(eff)) }

        var loads = [Double](repeating: 0, count: 3) // getloadavg takes double[] on macOS
        if getloadavg(&loads, 3) == 3 {
            m["load_1m"] = .num(rounded(loads[0]))
            m["load_5m"] = .num(rounded(loads[1]))
            m["load_15m"] = .num(rounded(loads[2]))
        }

        if prevTicks.count == ticks.count, !prevTicks.isEmpty {
            var busy = 0.0, total = 0.0
            for i in ticks.indices {
                let dUser = Double(ticks[i][0] &- prevTicks[i][0])
                let dSys = Double(ticks[i][1] &- prevTicks[i][1])
                let dIdle = Double(ticks[i][2] &- prevTicks[i][2])
                let dNice = Double(ticks[i][3] &- prevTicks[i][3])
                total += dUser + dSys + dIdle + dNice
                busy += dUser + dSys + dNice
            }
            m["utilization_pct"] = .num(total > 0 ? rounded(100.0 * busy / total) : 0)
        } else {
            m["utilization_pct"] = .num(0) // first sample: priming only
        }
        return m
    }

    /// Per-logical-CPU tick counts [user, system, idle, nice].
    private func readTicks() -> [[UInt32]]? {
        var cpuCount: natural_t = 0
        var infoPtr: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &infoPtr, &infoCount)
        guard kr == KERN_SUCCESS, let ptr = infoPtr else { return nil }

        var out: [[UInt32]] = []
        out.reserveCapacity(Int(cpuCount))
        for i in 0..<Int(cpuCount) {
            out.append((0..<4).map { UInt32(ptr[i * 4 + $0]) }) // user, system, idle, nice
        }

        let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size)
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: Int(bitPattern: ptr))), size)
        return out
    }
}
