import Darwin
import Foundation
import Testing
@testable import InferBarCore

private func counters(_ rx: UInt64, _ tx: UInt64) -> InterfaceCounters {
    InterfaceCounters(rxBytes: rx, txBytes: tx)
}

/// lo0's received bytes as Apple's netstat reports them.
private func netstatLoopbackBytes() throws -> UInt64? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
    process.arguments = ["-ibn", "-I", "lo0"]
    process.standardOutput = pipe
    try process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    // Columns are counted from the end because lo0 has no address:
    // ... Ibytes Opkts Oerrs Obytes Coll
    let link = output.split(separator: "\n").first { $0.contains("<Link#") }
    let fields = link?.split(separator: " ") ?? []
    return fields.count >= 5 ? UInt64(fields[fields.count - 5]) : nil
}

@Suite struct NetworkCollectorTests {

    private func collector(
        _ readings: [[String: InterfaceCounters]], secondsApart: TimeInterval = 1
    ) -> NetworkCollector {
        var next = 0
        var time = Date(timeIntervalSince1970: 0)
        return NetworkCollector(
            readCounters: { defer { next += 1 }; return readings[next] },
            now: { defer { time += secondsApart }; return time }
        )
    }

    private func rates(_ m: Metrics?) -> [Double?] {
        [m?["rx_bytes_per_s"]?.double, m?["tx_bytes_per_s"]?.double]
    }

    @Test func reportsBytesPerSecondFromTheSecondSample() {
        let c = collector(
            [["en0": counters(1000, 500)], ["en0": counters(5000, 1500)]],
            secondsApart: 2
        )
        #expect(rates(c.sample()) == [nil, nil])
        #expect(rates(c.sample()) == [2000, 500])
    }

    @Test func keepsCountingPast4GiB() {
        let c = collector([
            ["en0": counters(4_294_000_000, 4_294_000_000)],
            ["en0": counters(4_296_000_000, 4_295_000_000)]
        ])
        _ = c.sample()
        #expect(rates(c.sample()) == [2_000_000, 1_000_000])
    }

    @Test func oneInterfaceComingGoingOrResettingDoesNotDistortTheOthers() {
        let c = collector([
            ["en0": counters(1000, 500), "utun0": counters(900_000, 100)],
            // utun0 is gone and utun1 arrives with traffic already counted.
            ["en0": counters(3000, 700), "utun1": counters(5_000_000, 40)],
            // en0 starts over from zero.
            ["en0": counters(100, 10), "utun1": counters(5_000_500, 90)]
        ])
        _ = c.sample()
        #expect(rates(c.sample()) == [2000, 200])
        #expect(rates(c.sample()) == [500, 50])
    }

    @Test func countsOnlyEthernetLinksNotLoopbackTunnelsOrBridges() {
        #expect(NetworkCollector.isCountedInterface(type: UInt8(IFT_ETHER)))
        #expect(!NetworkCollector.isCountedInterface(type: UInt8(IFT_LOOP)))
        #expect(!NetworkCollector.isCountedInterface(type: UInt8(IFT_OTHER))) // utun*, ipsec*
        #expect(!NetworkCollector.isCountedInterface(type: UInt8(IFT_PPP)))
        #expect(!NetworkCollector.isCountedInterface(type: UInt8(IFT_GIF)))
        #expect(!NetworkCollector.isCountedInterface(type: UInt8(IFT_STF)))
        #expect(!NetworkCollector.isCountedInterface(type: UInt8(IFT_BRIDGE)))
    }

    @Test func defaultCountersExcludeLoopbackAndTunnelInterfaces() throws {
        let live = try #require(NetworkCollector.systemCounters())
        let excluded = live.keys.filter {
            $0.hasPrefix("lo") || $0.hasPrefix("utun") || $0.hasPrefix("ipsec")
                || $0.hasPrefix("ppp") || $0.hasPrefix("gif") || $0.hasPrefix("stf")
                || $0.hasPrefix("bridge")
        }.sorted()
        #expect(excluded.isEmpty)
    }

    // Most interface APIs hand third-party apps only the low 32 bits. This can
    // tell them apart once loopback has carried more than 4 GiB since boot.
    @Test func readsTheSameFullCountAsNetstat() throws {
        func ours() -> UInt64? {
            NetworkCollector.systemCounters { name, _ in name == "lo0" }?["lo0"]?.rxBytes
        }
        let before = try #require(ours())
        let netstat = try #require(try netstatLoopbackBytes())
        let after = try #require(ours())
        #expect(before <= netstat)
        #expect(netstat <= after)
    }
}
