import Foundation
import Darwin
import CoreWLAN

/// Cumulative byte counters of one network interface.
struct InterfaceCounters: Equatable {
    var rxBytes: UInt64
    var txBytes: UInt64
}

/// Network throughput from per-interface byte counters (deltas), plus Wi-Fi
/// SSID/signal from CoreWLAN.
public final class NetworkCollector: Collector {
    public let name = "network"
    public let interval: TimeInterval = 1.0

    private let readCounters: () -> [String: InterfaceCounters]?
    private let now: () -> Date
    private var previous: [String: InterfaceCounters] = [:]
    private var prevTime: Date?

    public convenience init() {
        self.init(readCounters: {
            NetworkCollector.systemCounters()
        })
    }

    init(
        readCounters: @escaping () -> [String: InterfaceCounters]?,
        now: @escaping () -> Date = Date.init
    ) {
        self.readCounters = readCounters
        self.now = now
    }

    public func sample() -> Metrics? {
        guard let counters = readCounters() else { return nil }
        let date = now()
        defer { previous = counters; prevTime = date }

        var m: Metrics = [:]
        if let prevTime {
            let dt = date.timeIntervalSince(prevTime)
            if dt > 0 {
                let moved = Self.bytesMoved(from: previous, to: counters)
                m["rx_bytes_per_s"] = .num(rounded(Double(moved.rxBytes) / dt))
                m["tx_bytes_per_s"] = .num(rounded(Double(moved.txBytes) / dt))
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

    /// Traffic between two readings. Taken per interface, so one that appears,
    /// disappears or restarts its count can't distort the others' share.
    static func bytesMoved(
        from old: [String: InterfaceCounters], to new: [String: InterfaceCounters]
    ) -> InterfaceCounters {
        var moved = InterfaceCounters(rxBytes: 0, txBytes: 0)
        for (name, current) in new {
            guard let last = old[name],
                  current.rxBytes >= last.rxBytes,
                  current.txBytes >= last.txBytes else { continue }
            moved.rxBytes += current.rxBytes - last.rxBytes
            moved.txBytes += current.txBytes - last.txBytes
        }
        return moved
    }

    /// Only Ethernet/Wi-Fi links (`IFT_ETHER`), excluding loopback, tunnels
    /// (`utun*`, `ipsec*`, `ppp*`, `gif*`, `stf*`), and bridges so VPN traffic
    /// isn't counted on both the virtual tunnel and the physical link.
    static func isCountedInterface(type: UInt8) -> Bool {
        type == UInt8(IFT_ETHER)
    }

    /// Reads each included interface's 64-bit counters from the interface MIB.
    /// Don't switch to `getifaddrs` or `NET_RT_IFLIST2`: for third-party apps the
    /// kernel truncates both to 32 bits (wrapping every 4 GiB) and rounds them
    /// down to 1 KiB, `if_data64` included.
    static func systemCounters(
        where include: (_ name: String, _ type: UInt8) -> Bool = { _, type in
            isCountedInterface(type: type)
        }
    ) -> [String: InterfaceCounters]? {
        guard let list = if_nameindex() else { return nil }
        defer { if_freenameindex(list) }

        var counters: [String: InterfaceCounters] = [:]
        var entry = list
        while entry.pointee.if_index != 0, let cName = entry.pointee.if_name {
            defer { entry += 1 }
            let name = String(cString: cName)
            var mib: [Int32] = [
                CTL_NET, PF_LINK, NETLINK_GENERIC,
                IFMIB_IFDATA, Int32(entry.pointee.if_index), IFDATA_GENERAL
            ]
            var data = ifmibdata()
            var size = MemoryLayout<ifmibdata>.size
            guard sysctl(&mib, u_int(mib.count), &data, &size, nil, 0) == 0 else { continue }
            guard include(name, data.ifmd_data.ifi_type) else { continue }
            counters[name] = InterfaceCounters(
                rxBytes: data.ifmd_data.ifi_ibytes, txBytes: data.ifmd_data.ifi_obytes
            )
        }
        return counters
    }
}
