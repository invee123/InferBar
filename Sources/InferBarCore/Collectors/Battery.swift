import Foundation
import IOKit

/// Battery state from AppleSmartBattery properties (no sudo required).
/// Returns nil on machines without a battery service.
public final class BatteryCollector: Collector {
    public let name = "battery"
    public let interval: TimeInterval = 5.0

    public init() {}

    public func sample() -> Metrics? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else { return nil }

        func num(_ key: String) -> Double? { (dict[key] as? NSNumber)?.doubleValue }
        // On macOS 27 Design/FullChargeCapacity live only inside the BatteryData
        // property. IOKit hands it back as a dictionary (ioreg renders that as an
        // ASCII blob); scan for "Key"=number if some OS ships it as a string.
        func blobNum(_ key: String) -> Double? {
            switch dict["BatteryData"] {
            case let d as [String: Any]:
                if let n = d[key] as? NSNumber { return n.doubleValue }
                if let s = d[key] as? String { return Double(s) }
                return nil
            case let blob as String:
                let needle = "\"\(key)\"="
                guard let r = blob.range(of: needle) else { return nil }
                var s = Substring(blob[r.upperBound...])
                while let c = s.first, !c.isNumber && c != "." { s.removeFirst() }
                // Strip trailing non-numeric chars (usually a closing quote)
                while s.last.map({ !$0.isNumber && $0 != "." }) ?? false { s.removeLast() }
                return Double(s)
            default:
                return nil
            }
        }
        var m: Metrics = [:]

        if let cur = num("CurrentCapacity"), let maxCap = num("MaxCapacity"), maxCap > 0 {
            m["percent"] = .num(rounded(100.0 * cur / maxCap))
        }
        if let design = num("DesignCapacity") ?? blobNum("DesignCapacity"), design > 0,
           let full = num("FullChargeCapacity") ?? blobNum("FullChargeCapacity") ?? blobNum("AppleRawMaxCapacity") {
            m["health_pct"] = .num(rounded(100.0 * full / design))
        }
        if let cycles = num("CycleCount") { m["cycle_count"] = .num(cycles) }
        m["is_charging"] = .bool((dict["IsCharging"] as? NSNumber)?.boolValue ?? false)
        m["external_connected"] = .bool((dict["ExternalConnected"] as? NSNumber)?.boolValue ?? false)

        // Instantaneous power: Voltage (mV) * Amperage (mA) / 1e6 -> W.
        // Amperage is negative while discharging, positive while charging.
        if let v = num("Voltage"), let i = num("Amperage") {
            m["power_watts"] = .num(rounded(v * i / 1_000_000.0))
        }
        return m
    }
}
