import Foundation
import Darwin

/// A data source for one UI module. `sample()` returns nil when the module is
/// unavailable on this machine; the UI hides it (plan §5 graceful degradation).
public protocol Collector: AnyObject {
    /// Stable identifier, e.g. "cpu". Used as the JSON key in snapshots.
    var name: String { get }
    /// Suggested sampling interval in seconds.
    var interval: TimeInterval { get }
    func sample() -> Metrics?
}

// MARK: - sysctl helpers (shared by several collectors)

func sysctlU32(_ name: String) -> UInt32? {
    var value: UInt32 = 0
    var size = MemoryLayout<UInt32>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return value
}

func sysctlU64(_ name: String) -> UInt64? {
    var value: UInt64 = 0
    var size = MemoryLayout<UInt64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return value
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

/// Round to `places` decimals (keeps snapshot JSON compact).
func rounded(_ v: Double, _ places: Int = 2) -> Double {
    let f = pow(10.0, Double(places))
    return (v * f).rounded() / f
}
