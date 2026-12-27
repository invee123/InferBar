import Foundation
import Darwin

/// Process count + top consumers via proc_listpids / proc_pidinfo(PROC_PIDTASKINFO).
/// First sample primes the CPU tick deltas (top_cpu empty on first pass).
public final class ProcessesCollector: Collector {
    public let name = "processes"
    public let interval: TimeInterval = 2.0

    private var prevTicks: [pid_t: UInt64] = [:]
    private var prevTime: Date?

    public init() {}

    public func sample() -> Metrics? {
        guard let pids = listPids() else { return nil }
        let now = Date()
        let dt = prevTime.map { now.timeIntervalSince($0) } ?? 0

        struct Proc { let pid: pid_t; let name: String; let mem: UInt64; let ticks: UInt64 }
        var procs: [Proc] = []
        for pid in pids {
            var ti = proc_taskinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, Int32(MemoryLayout<proc_taskinfo>.size)) == MemoryLayout<proc_taskinfo>.size else { continue }
            // Physical footprint (Activity Monitor's "Memory" column) comes from
            // proc_pid_rusage, not proc_taskinfo.
            // rusage_info_t is `void *` and the kernel fills the buffer IN PLACE at
            // the address passed as arg 3 (no out-param, no free). We must hand it
            // storage of a full rusage_info_v4 (296 B) — anything smaller gets
            // overwritten past its end (stack canary abort).
            var ri = rusage_info_v4()
            let mem: UInt64 = withUnsafeMutableBytes(of: &ri) { buf -> UInt64 in
                guard let base = buf.baseAddress else { return 0 }
                let rpPtr = base.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                guard proc_pid_rusage(pid, RUSAGE_INFO_V4, rpPtr) == 0 else { return 0 }
                return buf.load(as: rusage_info_v4.self).ri_phys_footprint
            }
            procs.append(Proc(pid: pid, name: procName(pid), mem: mem, ticks: ti.pti_total_user &+ ti.pti_total_system))
        }

        var m: Metrics = [:]
        m["count"] = .num(Double(procs.count))

        // Top 5 by physical footprint (Activity Monitor's "Memory" column).
        let topMem = procs.sorted { $0.mem > $1.mem }.prefix(5)
        m["top_mem"] = .arr(topMem.map { .obj(["name": .str($0.name), "mem_bytes": .num(Double($0.mem))]) })

        // Top 5 by CPU tick delta. pti_total_user/system are mach absolute time
        // units (verified: spike/pti-units-probe.swift, ratio 0.99997 vs a 1s
        // single-core spin). Convert to seconds via mach_timebase_info; report
        // % of ONE core (Activity Monitor convention), so a busy box can show >100.
        if dt > 0 {
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            let nsPerTick = Double(tb.numer) / Double(tb.denom)
            var deltas: [(String, Double)] = []
            for p in procs {
                guard let prev = prevTicks[p.pid] else { continue }
                let dsec = Double(p.ticks &- prev) * nsPerTick / 1e9
                if dsec > 0 { deltas.append((p.name, 100.0 * dsec / dt)) }
            }
            m["top_cpu"] = .arr(deltas.sorted { $0.1 > $1.1 }.prefix(5).map { .obj(["name": .str($0.0), "cpu_pct": .num(rounded($0.1))]) })
        }

        prevTicks = Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0.ticks) })
        prevTime = now
        return m
    }

    /// Converts the byte-size estimate returned by `proc_listpids(..., nil, 0)`
    /// into a `pid_t` element count (plus headroom for processes spawned between
    /// the size query and the read).
    static func pidCapacity(forBytes byteCount: Int, headroom: Int = 32) -> Int {
        guard byteCount > 0 else { return 0 }
        let stride = MemoryLayout<pid_t>.size
        let baseCount = (byteCount + stride - 1) / stride
        return baseCount + max(0, headroom)
    }

    private func listPids() -> [pid_t]? {
        // Signature: (uint32 type, uint32 typeinfo, void *buffer, int buffersize).
        // proc_listpids returns the required buffer size in BYTES, not PID count.
        let estimatedBytes = Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0))
        guard estimatedBytes > 0 else { return estimatedBytes == 0 ? [] : nil }
        let count = Self.pidCapacity(forBytes: estimatedBytes)
        let bufferBytes = count * MemoryLayout<pid_t>.size
        guard bufferBytes <= Int(Int32.max) else { return nil }
        var pids = [pid_t](repeating: 0, count: count)
        let n = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(bufferBytes))
        guard n > 0 else { return nil }
        let returnedCount = min(count, Int(n) / MemoryLayout<pid_t>.size)
        return Array(pids.prefix(returnedCount))
    }

    private func procName(_ pid: pid_t) -> String {
        var buf = [Int8](repeating: 0, count: 256)
        guard proc_name(pid, &buf, 256) > 0 else { return "pid \(pid)" }
        return String(cString: buf)
    }
}
