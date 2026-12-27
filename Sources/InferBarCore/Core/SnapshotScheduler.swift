import Foundation

/// Coordinates periodic sampling across fast local collectors and slower
/// blocking HTTP collectors (e.g. LM Studio and llama.cpp).
///
/// Key properties:
/// - Respects each collector's `interval` (with small jitter tolerance).
/// - Runs blocking HTTP collectors off the fast-path serial queue so local
///   system metrics never stall behind network timeouts.
/// - Deduplicates in-flight calls per async collector.
/// - Pauses periodic polling while inactive (popover closed) for zero idle
///   polling overhead, and resumes immediately when activated. After a long
///   pause the delta collectors are re-primed first, so rates never average
///   over the time the popover was closed. Nothing is delivered until that
///   finishes, so readings from before the pause are never sent as new.
final class SnapshotScheduler {

    private let fastCollectors: [Collector]
    private let asyncCollectors: [Collector]
    private let fastQueue: DispatchQueue
    private let asyncQueue: DispatchQueue
    private let deliveryQueue: DispatchQueue?
    private let now: () -> Date
    private let tickInterval: TimeInterval
    private let intervalTolerance: TimeInterval
    private let primeDelay: TimeInterval
    private let staleAfter: TimeInterval

    private let lock = NSLock()
    private var isActive = false
    private var isStopped = false
    private var primingStarted = false
    private var primed = false
    private var isRepriming = false // fast readings are old; hold snapshots back
    private var latestMetrics: [String: Metrics] = [:]
    private var lastSampledAt: [String: Date] = [:]
    private var inFlightAsync: Set<String> = []
    private var timer: DispatchSourceTimer?

    var onSnapshot: (([String: Value]) -> Void)?

    init(
        fastCollectors: [Collector],
        asyncCollectors: [Collector],
        tickInterval: TimeInterval = 1.0,
        intervalTolerance: TimeInterval = 0.2, // above the timer's 0.1 s leeway
        primeDelay: TimeInterval = 0.5,
        staleAfter: TimeInterval = 5,
        now: @escaping () -> Date = Date.init,
        deliveryQueue: DispatchQueue? = .main
    ) {
        self.fastCollectors = fastCollectors
        self.asyncCollectors = asyncCollectors
        self.tickInterval = max(0.05, tickInterval)
        self.intervalTolerance = max(0, intervalTolerance)
        self.primeDelay = max(0, primeDelay)
        self.staleAfter = max(0, staleAfter)
        self.now = now
        self.deliveryQueue = deliveryQueue
        self.fastQueue = DispatchQueue(label: "com.inferbar.sampler.fast", qos: .userInitiated)
        self.asyncQueue = DispatchQueue(
            label: "com.inferbar.sampler.async",
            qos: .utility,
            attributes: .concurrent
        )

        let timer = DispatchSource.makeTimerSource(queue: fastQueue)
        timer.schedule(deadline: .distantFuture)
        timer.setEventHandler { [weak self] in
            self?.handleTimerTick()
        }
        timer.resume()
        self.timer = timer
    }

    deinit {
        stop()
    }

    var isPollingActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return isActive && !isStopped
    }

    /// True when the last delivered readings predate a pause, so showing them
    /// would present old numbers as current.
    var isSnapshotStale: Bool {
        fastBaselinesAreStale(at: now())
    }

    var currentSnapshot: [String: Value] {
        lock.lock(); defer { lock.unlock() }
        return buildSnapshotLocked(at: now())
    }

    /// Runs a single startup warm-up pass (priming delta-based fast collectors and
    /// fetching async collectors once in parallel), then stays idle until `setActive(true)`.
    func primeAndStartIdle() {
        lock.lock()
        guard !isStopped, !primingStarted else {
            lock.unlock()
            return
        }
        primingStarted = true
        lock.unlock()

        fastQueue.async { [weak self] in
            guard let self else { return }
            guard !self.checkStopped() else { return }

            // Kick off slow HTTP LLM collectors in parallel right away (once, not twice).
            self.primeFastCollectors(thenDispatchAsync: true)
        }
    }

    /// Samples the fast collectors once to set their delta baselines (and, on
    /// first launch, enumerate SMC keys), then delivers a real sample after
    /// `primeDelay`. Must run on `fastQueue`.
    private func primeFastCollectors(thenDispatchAsync force: Bool) {
        lock.lock()
        isRepriming = !fastCollectors.isEmpty
        lock.unlock()

        for collector in fastCollectors {
            _ = collector.sample()
        }
        dispatchDueAsyncCollectors(at: now(), force: force)

        let finishPrime = { [weak self] in
            guard let self, !self.checkStopped() else { return }
            self.lock.lock()
            self.primed = true
            self.lock.unlock()
            self.runDueFastCollectors(at: self.now(), force: true)
        }

        if primeDelay > 0 {
            fastQueue.asyncAfter(deadline: .now() + primeDelay, execute: finishPrime)
        } else {
            finishPrime()
        }
    }

    private func resume() {
        guard isPollingActive else { return }
        let date = now()
        if fastBaselinesAreStale(at: date) {
            primeFastCollectors(thenDispatchAsync: false)
        } else {
            runTick(at: date, force: false)
        }
    }

    private func fastBaselinesAreStale(at date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let last = fastCollectors.compactMap({ lastSampledAt[$0.name] }).max() else { return false }
        return date.timeIntervalSince(last) > staleAfter
    }

    /// Activates or pauses periodic polling (tied to popover visibility).
    func setActive(_ active: Bool) {
        var shouldTriggerImmediateTick = false
        var shouldPrime = false

        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        if active == isActive {
            lock.unlock()
            return
        }
        isActive = active
        if active {
            let leeway = DispatchTimeInterval.milliseconds(
                max(10, Int(min(0.1, tickInterval * 0.1) * 1000))
            )
            timer?.schedule(
                deadline: .now() + tickInterval,
                repeating: tickInterval,
                leeway: leeway
            )
            if primed {
                shouldTriggerImmediateTick = true
            } else if !primingStarted {
                shouldPrime = true
            }
        } else {
            timer?.schedule(deadline: .distantFuture)
        }
        lock.unlock()

        if shouldPrime {
            primeAndStartIdle()
        } else if shouldTriggerImmediateTick {
            fastQueue.async { [weak self] in self?.resume() }
        }
    }

    /// Forces an immediate one-shot refresh of all collectors (even while idle).
    func refreshNow() {
        guard !checkStopped() else { return }
        fastQueue.async { [weak self] in
            guard let self, !self.checkStopped() else { return }
            let date = self.now()
            if self.fastBaselinesAreStale(at: date) {
                self.primeFastCollectors(thenDispatchAsync: true)
            } else {
                self.runTick(at: date, force: true)
            }
        }
    }

    /// Stops all scheduled polling cleanly. Safe to call multiple times.
    func stop() {
        lock.lock()
        isStopped = true
        isActive = false
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    // MARK: - Tick execution (internal for deterministic testing)

    /// Runs due fast collectors synchronously on the caller's queue and dispatches
    /// due async collectors concurrently off the fast path.
    func runTick(at date: Date, force: Bool = false) {
        guard !checkStopped() else { return }
        runDueFastCollectors(at: date, force: force)
        dispatchDueAsyncCollectors(at: date, force: force)
    }

    private func handleTimerTick() {
        guard isPollingActive else { return }
        runTick(at: now(), force: false)
    }

    private func runDueFastCollectors(at date: Date, force: Bool) {
        let due: [Collector]
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        due = fastCollectors.filter { isDueLocked($0, at: date, force: force) }
        lock.unlock()

        guard !due.isEmpty else { return }

        var sampled: [(String, Metrics?)] = []
        sampled.reserveCapacity(due.count)
        for collector in due {
            sampled.append((collector.name, collector.sample()))
        }

        let snapshot: [String: Value]?
        lock.lock()
        if isStopped {
            snapshot = nil
        } else {
            for (name, metrics) in sampled {
                if let metrics {
                    latestMetrics[name] = metrics
                } else {
                    latestMetrics.removeValue(forKey: name)
                }
                lastSampledAt[name] = date
            }
            isRepriming = false
            snapshot = buildSnapshotLocked(at: date)
        }
        lock.unlock()

        if let snapshot {
            deliver(snapshot)
        }
    }

    private func dispatchDueAsyncCollectors(at date: Date, force: Bool) {
        let toRun: [Collector]
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        var selected: [Collector] = []
        for collector in asyncCollectors {
            guard !inFlightAsync.contains(collector.name) else { continue }
            guard isDueLocked(collector, at: date, force: force) else { continue }
            inFlightAsync.insert(collector.name)
            // Timed from dispatch, so the sample's duration isn't added to the interval.
            lastSampledAt[collector.name] = date
            selected.append(collector)
        }
        toRun = selected
        lock.unlock()

        for collector in toRun {
            asyncQueue.async { [weak self] in
                guard let self else { return }
                let result = collector.sample()
                let completedAt = self.now()

                let snapshot: [String: Value]?
                self.lock.lock()
                self.inFlightAsync.remove(collector.name)
                if self.isStopped {
                    snapshot = nil
                } else {
                    if let result {
                        self.latestMetrics[collector.name] = result
                    } else {
                        self.latestMetrics.removeValue(forKey: collector.name)
                    }
                    snapshot = self.isRepriming ? nil : self.buildSnapshotLocked(at: completedAt)
                }
                self.lock.unlock()

                if let snapshot {
                    self.deliver(snapshot)
                }
            }
        }
    }

    private func isDueLocked(_ collector: Collector, at date: Date, force: Bool) -> Bool {
        if force { return true }
        guard let last = lastSampledAt[collector.name] else { return true }
        let tol = min(intervalTolerance, collector.interval * 0.25)
        let elapsed = date.timeIntervalSince(last)
        // A negative value means the wall clock was set back; don't wait it out.
        return elapsed < 0 || elapsed >= collector.interval - tol
    }

    private func buildSnapshotLocked(at date: Date) -> [String: Value] {
        var snapshot: [String: Value] = ["timestamp": .str(date.ISO8601Format())]
        for (name, metrics) in latestMetrics {
            snapshot[name] = .obj(metrics)
        }
        return snapshot
    }

    private func deliver(_ snapshot: [String: Value]) {
        guard let onSnapshot else { return }
        if let deliveryQueue {
            deliveryQueue.async {
                onSnapshot(snapshot)
            }
        } else {
            onSnapshot(snapshot)
        }
    }

    private func checkStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return isStopped
    }
}
