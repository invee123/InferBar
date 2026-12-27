import Foundation
import Darwin
import IOKit

/// Disk capacity via statfs("/"), throughput from IOBlockStorageDriver
/// "Statistics" byte counters (deltas). First sample primes the delta state.
public final class DiskCollector: Collector {
    public let name = "disk"
    public let interval: TimeInterval = 1.0

    private var prevReads: UInt64?
    private var prevWrites: UInt64?
    private var prevTime: Date?

    public init() {}

    public func sample() -> Metrics? {
        var m: Metrics = [:]

        var fs = statfs()
        if statfs("/", &fs) == 0 {
            let bsize = UInt64(fs.f_bsize)
            let total = UInt64(fs.f_blocks) * bsize
            let free = UInt64(fs.f_bavail) * bsize
            m["total_bytes"] = .num(Double(total))
            m["free_bytes"] = .num(Double(free))
            if total > 0 { m["used_pct"] = .num(rounded(100.0 * Double(total - free) / Double(total))) }
        }

        if let (reads, writes) = ioStats() {
            defer { prevReads = reads; prevWrites = writes; prevTime = Date() }
            if let pr = prevReads, let pw = prevWrites, let pt = prevTime,
               reads >= pr, writes >= pw {
                let dt = Date().timeIntervalSince(pt)
                if dt > 0 {
                    m["read_bytes_per_s"] = .num(rounded(Double(reads - pr) / dt))
                    m["write_bytes_per_s"] = .num(rounded(Double(writes - pw) / dt))
                }
            }
        }
        return m.isEmpty ? nil : m
    }

    /// Sum of "Bytes (Read)" / "Bytes (Write)" across all IOBlockStorageDriver services.
    private func ioStats() -> (UInt64, UInt64)? {
        let match = IOServiceMatching("IOBlockStorageDriver")
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        var reads: UInt64 = 0, writes: UInt64 = 0
        var found = false
        while true {
            let service = IOIteratorNext(iter)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let stats = dict["Statistics"] as? [String: Any] else { continue }
            if let r = (stats["Bytes (Read)"] as? NSNumber)?.uint64Value { reads += r; found = true }
            if let w = (stats["Bytes (Write)"] as? NSNumber)?.uint64Value { writes += w; found = true }
        }
        return found ? (reads, writes) : nil
    }
}
