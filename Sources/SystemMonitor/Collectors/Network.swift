import Foundation
import Darwin
import CoreWLAN

/// Interface byte counters via getifaddrs (deltas), plus Wi-Fi SSID/signal
/// from CoreWLAN. Note: ifi_ibytes/obytes are 32-bit on macOS and wrap at
/// ~4 GB per interface since boot — deltas handle normal use, a wrap shows
/// as one spike (documented in results.md).
final class NetworkCollector: Collector {
    let name = "network"
    let interval: TimeInterval = 1.0

    private var prevRx: UInt64?
    private var prevTx: UInt64?
    private var prevTime: Date?

    func sample() -> Metrics? {
        guard let (rx, tx) = interfaceBytes() else { return nil }
        defer { prevRx = rx; prevTx = tx; prevTime = Date() }

        // Detect 32-bit counter wrap (ifi_ibytes/obytes cap at ~4 GB per boot).
        // If the new raw value is less than the previous one, a wrap occurred in
        // between — skip this sample to avoid a ~2^64 spike.
        if let prx = prevRx, rx < prx { return nil }
        if let ptx = prevTx, tx < ptx { return nil }

        var m: Metrics = [:]
        if let prx = prevRx, let ptx = prevTx, let pt = prevTime {
            let dt = Date().timeIntervalSince(pt)
            if dt > 0 {
                m["rx_bytes_per_s"] = .num(rounded(Double(rx &- prx) / dt))
                m["tx_bytes_per_s"] = .num(rounded(Double(tx &- ptx) / dt))
            }
        }

        // Wi-Fi details (nil-tolerant: no interface, or location permission not granted).
        if let wifi = CWWiFiClient.shared().interface() {
            // ssid imports as a method; rssiValue is NSInteger dBm (0 when not associated).
            m["wifi_ssid"] = .str(wifi.ssid() ?? "")
            let rssi = wifi.rssiValue()
            if rssi != 0 { m["wifi_rssi_dbm"] = .num(Double(rssi)) }
        }
        return m
    }

    /// Sum of ifi_ibytes/obytes across all non-loopback AF_LINK interfaces.
    private func interfaceBytes() -> (UInt64, UInt64)? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var rx: UInt64 = 0, tx: UInt64 = 0
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            guard let addr = p.pointee.ifa_addr else { continue }
            guard addr.pointee.sa_family == UInt8(AF_LINK) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            if name.hasPrefix("lo") { continue }
            if let dataPtr = p.pointee.ifa_data {
                let d = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                rx += UInt64(d.ifi_ibytes)
                tx += UInt64(d.ifi_obytes)
            }
        }
        return (rx, tx)
    }
}
