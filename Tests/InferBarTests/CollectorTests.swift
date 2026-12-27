import AppKit
import Testing
@testable import InferBarCore

@Suite struct BatteryParsingTests {

    @Test func readsHealthFromABatteryDataDictionary() {
        let m = BatteryCollector.parseMetrics(from: [
            "CurrentCapacity": 50, "MaxCapacity": 100, "CycleCount": 12,
            "IsCharging": false, "ExternalConnected": true,
            "Voltage": 12000, "Amperage": -1500,
            "BatteryData": ["DesignCapacity": 8000, "FullChargeCapacity": "7200"] as [String: Any]
        ])
        #expect(m["percent"]?.double == 50)
        #expect(m["health_pct"]?.double == 90)
        #expect(m["cycle_count"]?.double == 12)
        #expect(m["external_connected"]?.bool == true)
        #expect(m["power_watts"]?.double == -18)
    }

    @Test func readsHealthFromAnIoregStyleString() {
        let blob = #"{"DesignCapacity"=8000,"AppleRawMaxCapacity"="6000"}"#
        #expect(BatteryCollector.batteryDataNumber("DesignCapacity", in: blob) == 8000)
        #expect(BatteryCollector.batteryDataNumber("AppleRawMaxCapacity", in: blob) == 6000)
        #expect(BatteryCollector.parseMetrics(from: ["BatteryData": blob])["health_pct"]?.double == 75)
    }

    @Test func omitsWhatItCannotRead() {
        #expect(BatteryCollector.batteryDataNumber("DesignCapacity", in: #""DesignCapacity"=}"#) == nil)
        #expect(BatteryCollector.batteryDataNumber("DesignCapacity", in: nil) == nil)
        let m = BatteryCollector.parseMetrics(from: ["CurrentCapacity": 5, "MaxCapacity": 0])
        #expect(m["percent"] == nil)
        #expect(m["health_pct"] == nil)
        #expect(m["power_watts"] == nil)
    }
}

private final class FakeSMC: SMCClientProtocol {
    let keys: [String]
    var enumerations = 0

    init(keys: [String]) { self.keys = keys }

    func enumerateTempKeys() -> [String] { enumerations += 1; return keys }

    func readFlt(_ name: String) -> Float? {
        keys.contains(name) ? (name == "PSTR" ? 20.5 : 50) : nil
    }
}

@Suite struct SMCTests {

    @Test func matchesTheKernelStructLayout() {
        #expect(MemoryLayout<SMCKeyData>.size == 80)
        #expect(MemoryLayout<SMCKeyData>.offset(of: \.result) == 40)
        #expect(MemoryLayout<SMCKeyData>.offset(of: \.data32) == 44)
        #expect(MemoryLayout<SMCKeyData>.offset(of: \.bytesW0) == 48)
    }

    @Test func encodesFourCharacterCodes() {
        #expect(fourCC("flt ") == 0x666C_7420)
        #expect(fourCC("#KEY") == 0x234B_4559)
        #expect(smcKeyName(fourCC("Tp01")) == "Tp01")
    }

    private func sampleRepeatedly(
        seconds: Int, factory: @escaping () throws -> SMCClientProtocol
    ) -> SMCCollector {
        var time = Date(timeIntervalSince1970: 0)
        let collector = SMCCollector(
            clientFactory: factory, thermalPressureProvider: { nil }, now: { time }
        )
        for second in 0..<seconds {
            time = Date(timeIntervalSince1970: Double(second))
            _ = collector.sample()
        }
        return collector
    }

    @Test func stopsRetryingWhenThereIsNoSMC() {
        var opens = 0
        _ = sampleRepeatedly(seconds: 5000) { opens += 1; throw SMCError.noService }
        #expect(opens == 1)
    }

    @Test func backsOffThenGivesUpOnOpenFailures() {
        var time = 0.0
        var opens: [Double] = []
        let collector = SMCCollector(
            clientFactory: { opens.append(time); throw SMCError.noEndpoint },
            thermalPressureProvider: { nil },
            now: { Date(timeIntervalSince1970: time) }
        )
        for second in 0..<5000 {
            time = Double(second)
            _ = collector.sample()
        }
        // 60 s, then 300 s, then 900 s apart, then never again.
        #expect(opens == [0, 60, 360, 1260])
    }

    @Test func boundsEnumerationWhenNoKeysAreFound() {
        let smc = FakeSMC(keys: [])
        _ = sampleRepeatedly(seconds: 5000) { smc }
        #expect(smc.enumerations == 4)
    }

    @Test func enumeratesOnceAndReportsTemperatures() {
        let smc = FakeSMC(keys: ["Tp01", "Tg05", "PSTR"])
        let collector = sampleRepeatedly(seconds: 10) { smc }
        let m = collector.sample()
        #expect(smc.enumerations == 1)
        #expect(m?["cpu_temp_avg_c"]?.double == 50)
        #expect(m?["gpu_temp_max_c"]?.double == 50)
        #expect(m?["system_power_watts"]?.double == 20.5)
    }
}

@Suite struct ProcessSizingTests {

    @Test func convertsAByteEstimateIntoAPIDCount() {
        #expect(ProcessesCollector.pidCapacity(forBytes: 4000) == 1032)
        #expect(ProcessesCollector.pidCapacity(forBytes: 5, headroom: 0) == 2)
        #expect(ProcessesCollector.pidCapacity(forBytes: 0) == 0)
    }
}

@Suite struct ValueCodingTests {

    @Test func roundTripsAsPlainJSON() throws {
        let value = Value.obj([
            "b": .bool(true), "n": .num(1.5), "one": .num(1),
            "s": .str("x"), "a": .arr([.num(0), .obj([:])])
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(value)
        #expect(String(decoding: data, as: UTF8.self)
                == #"{"a":[0,{}],"b":true,"n":1.5,"one":1,"s":"x"}"#)
        #expect(try JSONDecoder().decode(Value.self, from: data) == value)
    }

    @Test func rejectsNull() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Value.self, from: Data("[null]".utf8))
        }
    }
}

@Suite struct PopoverSessionTests {

    @Test func removesItsMonitorHoweverThePopoverCloses() {
        var added = 0, removed = 0
        var active: [Bool] = []
        let session = PopoverSessionController(
            addMonitor: { _ in added += 1; return added },
            removeMonitor: { _ in removed += 1 },
            onActiveChanged: { active.append($0) }
        )

        session.didOpen {}
        // AppKit closing the popover by itself (Esc, Space switch).
        session.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        #expect(!session.hasActiveMonitor)

        session.didOpen {}
        session.didOpen {}
        session.didClose()
        session.didClose()
        #expect(added == 3)
        #expect(removed == 3)
        #expect(active == [true, false, true, true, false, false])
    }
}
