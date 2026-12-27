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

        return Self.parseMetrics(from: dict)
    }

    /// Parses AppleSmartBattery IORegistry properties into collector metrics.
    static func parseMetrics(from dict: [String: Any]) -> Metrics {
        func num(_ key: String) -> Double? {
            guard let v = (dict[key] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
            return v
        }
        let batteryData = dict["BatteryData"]

        var m: Metrics = [:]

        if let cur = num("CurrentCapacity"), let maxCap = num("MaxCapacity"), maxCap > 0 {
            m["percent"] = .num(rounded(100.0 * cur / maxCap))
        }
        if let design = num("DesignCapacity") ?? batteryDataNumber("DesignCapacity", in: batteryData),
           design > 0,
           let full = num("FullChargeCapacity")
               ?? batteryDataNumber("FullChargeCapacity", in: batteryData)
               ?? batteryDataNumber("AppleRawMaxCapacity", in: batteryData) {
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

    /// Extracts a numeric value for `key` from `BatteryData`, which IOKit usually
    /// returns as a dictionary (`[String: Any]`) or, on some OS builds, as an
    /// ioreg-formatted ASCII string (`{"DesignCapacity"=8694,...}`).
    static func batteryDataNumber(_ key: String, in batteryData: Any?) -> Double? {
        switch batteryData {
        case let d as [String: Any]:
            if let n = d[key] as? NSNumber {
                let v = n.doubleValue
                return v.isFinite ? v : nil
            }
            if let s = d[key] as? String, let v = Double(s.trimmingCharacters(in: .whitespaces)), v.isFinite {
                return v
            }
            return nil
        case let blob as String:
            let needle = "\"\(key)\"="
            guard let r = blob.range(of: needle) else { return nil }
            var idx = r.upperBound
            while idx < blob.endIndex, blob[idx].isWhitespace || blob[idx] == "\"" {
                idx = blob.index(after: idx)
            }
            let numStart = idx
            if idx < blob.endIndex, blob[idx] == "-" || blob[idx] == "+" {
                idx = blob.index(after: idx)
            }
            var sawDigit = false
            var sawDot = false
            while idx < blob.endIndex {
                let c = blob[idx]
                if c.isASCII && c.isNumber {
                    sawDigit = true
                    idx = blob.index(after: idx)
                } else if c == "." && !sawDot {
                    sawDot = true
                    idx = blob.index(after: idx)
                } else {
                    break
                }
            }
            guard sawDigit, let value = Double(blob[numStart..<idx]), value.isFinite else { return nil }
            return value
        default:
            return nil
        }
    }
}
