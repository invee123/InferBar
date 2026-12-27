import Foundation
import Testing
@testable import InferBarCore

/// Reports how long ago it was last sampled, like the delta-based collectors do.
private final class FakeCollector: Collector {
    let name: String
    let interval: TimeInterval
    let calls = Box(0)
    private let clock: Box<Date>
    private let gate: DispatchSemaphore?
    private var lastSample: Date?

    init(_ name: String, interval: TimeInterval = 1, clock: Box<Date>, gate: DispatchSemaphore? = nil) {
        self.name = name
        self.interval = interval
        self.clock = clock
        self.gate = gate
    }

    func sample() -> Metrics? {
        calls.mutate { $0 += 1 }
        gate?.wait()
        let now = clock.value
        defer { lastSample = now }
        return ["window": .num(lastSample.map { now.timeIntervalSince($0) } ?? -1)]
    }
}

@Suite struct SnapshotSchedulerTests {

    private func makeScheduler(
        fast: [Collector], async: [Collector] = [], clock: Box<Date>
    ) -> SnapshotScheduler {
        // A huge tick keeps the real timer out of the way; tests drive ticks.
        SnapshotScheduler(
            fastCollectors: fast, asyncCollectors: async,
            tickInterval: 3600, primeDelay: 0,
            now: { clock.value }, deliveryQueue: nil
        )
    }

    private func window(_ snapshot: [String: Value], _ name: String) -> Double? {
        metrics(snapshot[name])?["window"]?.double
    }

    @Test func respectsEachCollectorsInterval() {
        let clock = Box(Date(timeIntervalSince1970: 0))
        let quick = FakeCollector("quick", interval: 1, clock: clock)
        let slow = FakeCollector("slow", interval: 5, clock: clock)
        let scheduler = makeScheduler(fast: [quick, slow], clock: clock)
        defer { scheduler.stop() }

        for second in 0..<10 {
            scheduler.runTick(at: Date(timeIntervalSince1970: Double(second)))
        }
        #expect(quick.calls.value == 10)
        #expect(slow.calls.value == 2)
    }

    @Test func aBlockedHTTPCollectorNeverStallsOrOverlaps() {
        let clock = Box(Date(timeIntervalSince1970: 0))
        let gate = DispatchSemaphore(value: 0)
        let fast = FakeCollector("fast", clock: clock)
        let http = FakeCollector("http", clock: clock, gate: gate)
        let scheduler = makeScheduler(fast: [fast], async: [http], clock: clock)
        defer { scheduler.stop() }

        scheduler.runTick(at: Date(timeIntervalSince1970: 0))
        #expect(waitUntil { http.calls.value == 1 })
        scheduler.runTick(at: Date(timeIntervalSince1970: 100))
        #expect(fast.calls.value == 2)
        #expect(http.calls.value == 1)

        gate.signal()
        #expect(waitUntil { scheduler.currentSnapshot["http"] != nil })
    }

    @Test func staysIdleAfterPrimingAndStopsForGood() {
        let clock = Box(Date(timeIntervalSince1970: 0))
        let fast = FakeCollector("fast", clock: clock)
        let scheduler = makeScheduler(fast: [fast], clock: clock)

        scheduler.primeAndStartIdle()
        #expect(waitUntil { scheduler.currentSnapshot["fast"] != nil })
        #expect(!scheduler.isPollingActive)

        scheduler.stop()
        scheduler.setActive(true)
        scheduler.runTick(at: Date(timeIntervalSince1970: 100))
        #expect(!scheduler.isPollingActive)
        #expect(fast.calls.value == 2)
    }

    @Test func reopeningAfterALongPauseDoesNotReportRatesOverThePause() {
        let clock = Box(Date(timeIntervalSince1970: 0))
        let fast = FakeCollector("fast", clock: clock)
        let scheduler = makeScheduler(fast: [fast], clock: clock)
        defer { scheduler.stop() }
        let delivered = Box<[[String: Value]]>([])
        scheduler.onSnapshot = { snapshot in delivered.mutate { $0.append(snapshot) } }

        scheduler.primeAndStartIdle()
        #expect(waitUntil { delivered.value.count == 1 })

        clock.value = Date(timeIntervalSince1970: 600)
        scheduler.setActive(true)
        #expect(waitUntil { delivered.value.count == 2 })
        #expect(window(delivered.value[1], "fast") == 0)
    }

    @Test func reopeningRightAwaySamplesOnce() {
        let clock = Box(Date(timeIntervalSince1970: 0))
        let fast = FakeCollector("fast", clock: clock)
        let scheduler = makeScheduler(fast: [fast], clock: clock)
        defer { scheduler.stop() }
        let delivered = Box<[[String: Value]]>([])
        scheduler.onSnapshot = { snapshot in delivered.mutate { $0.append(snapshot) } }

        scheduler.primeAndStartIdle()
        #expect(waitUntil { delivered.value.count == 1 })

        clock.value = Date(timeIntervalSince1970: 2)
        scheduler.setActive(true)
        #expect(waitUntil { delivered.value.count == 2 })
        #expect(fast.calls.value == 3)
        #expect(window(delivered.value[1], "fast") == 2)
    }
}
