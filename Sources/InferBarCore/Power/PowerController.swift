import Foundation

/// The power options this Mac offers, and what they are set to.
struct PowerState: Equatable {

    struct ChargeLimit: Equatable {
        /// nil when it can't be read.
        var current: Int?
        /// Limits that can be set right now, highest first. 100 means no limit.
        var options: [Int]
        /// Limits that become available once batt is set up, highest first.
        var optionsNeedingBatt: [Int]
    }

    var deviceName: String
    /// nil on Macs without a battery.
    var chargeLimit: ChargeLimit?
    /// nil on Macs without a lid.
    var staysAwakeWithLidClosed: Bool?

    var hasControls: Bool { chargeLimit != nil || staysAwakeWithLidClosed != nil }
}

/// Reads and changes the charge limit and lid sleep. The settings live in macOS
/// or batt, never in InferBar, so the state always reflects what is in force —
/// even if System Settings or a terminal changed it.
final class PowerController {

    enum Status: Equatable {
        case idle
        case busy(String)
        case failed(String)
    }

    /// Every limit the menu can offer; batt takes 10–100 in steps of 1.
    static let menuLimits = Array(stride(from: 100, through: 50, by: -5))

    // Main thread only.
    private(set) var state: PowerState?
    private(set) var status: Status = .idle
    var onChange: (() -> Void)?

    private let device: () -> MacDevice
    private let makeNative: () -> NativeChargeLimiting?
    private let batt: BattClient
    private let lid: LidSleep
    private let queue = DispatchQueue(label: "com.inferbar.power", qos: .userInitiated)
    private lazy var native = makeNative() // `queue` only

    init(
        device: @escaping () -> MacDevice = MacDevice.current,
        native: @escaping () -> NativeChargeLimiting? = { NativeChargeLimit() },
        batt: BattClient = BattClient(),
        lid: LidSleep = LidSleep()
    ) {
        self.device = device
        self.makeNative = native
        self.batt = batt
        self.lid = lid
    }

    /// Whether InferBar can install and start batt itself, i.e. Homebrew is here.
    var canSetUpBatt: Bool { batt.canInstall }
    var isBattInstalled: Bool { batt.binary != nil }

    // MARK: - Actions (call on the main thread)

    func reload() {
        queue.async { [weak self] in
            guard let self else { return }
            let state = self.readState()
            DispatchQueue.main.async {
                self.state = state
                self.onChange?()
            }
        }
    }

    /// Sets the limit, first installing and starting batt when `percent` needs it.
    func setChargeLimit(_ percent: Int) {
        let needsBatt = state?.chargeLimit?.optionsNeedingBatt.contains(percent) == true
        perform("Setting limit…") { controller in
            if needsBatt {
                try controller.batt.setUp { controller.report(.busy($0)) }
            }
            // A running batt keeps re-applying its own limit, so go through it.
            switch controller.batt.status() {
            case .running:
                try controller.batt.setLimit(percent)
            case .restricted:
                throw PowerControlError(message: "batt controls the limit, but only lets root change it")
            case .stopped, .notInstalled:
                guard let native = controller.native else {
                    throw PowerControlError(message: "This Mac has no charge limit without batt")
                }
                try native.setLimit(percent)
            }
        }
    }

    func setStaysAwakeWithLidClosed(_ enabled: Bool) {
        perform("Waiting for permission…") { try $0.lid.setDisabled(enabled) }
    }

    /// Drops an error the user has already seen.
    func dismissFailure() {
        guard case .failed = status else { return }
        status = .idle
        onChange?()
    }

    // MARK: - Internals

    private func perform(_ label: String, _ action: @escaping (PowerController) throws -> Void) {
        if case .busy = status { return }
        status = .busy(label)
        onChange?()
        queue.async { [weak self] in
            guard let self else { return }
            var outcome = Status.idle
            do {
                try action(self)
            } catch AdminCommandError.cancelled {
                // The user backed out; showing the unchanged setting is enough.
            } catch AdminCommandError.failed(let message) {
                outcome = .failed(message)
            } catch let error as PowerControlError {
                outcome = .failed(error.message)
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            let state = self.readState()
            DispatchQueue.main.async {
                self.state = state
                self.status = outcome
                self.onChange?()
            }
        }
    }

    private func report(_ status: Status) {
        DispatchQueue.main.async {
            self.status = status
            self.onChange?()
        }
    }

    private func readState() -> PowerState {
        let device = device()
        return PowerState(
            deviceName: device.name,
            chargeLimit: device.hasBattery ? readChargeLimit() : nil,
            staysAwakeWithLidClosed: lid.isDisabled()
        )
    }

    private func readChargeLimit() -> PowerState.ChargeLimit {
        let battStatus = batt.status()
        if case .running(let limit, let supported) = battStatus {
            return PowerState.ChargeLimit(
                current: limit,
                options: Self.menuLimits.filter { $0 == 100 || supported.contains($0) },
                optionsNeedingBatt: []
            )
        }
        let options = Array((native?.availableLimits() ?? []).reversed())
        // A root-only batt is already installed; setting it up again won't help.
        let missing = battStatus == .restricted ? [] : Self.menuLimits.filter {
            $0 != 100 && $0 < options.last ?? 100
        }
        return PowerState.ChargeLimit(
            current: native?.limit(),
            options: options,
            optionsNeedingBatt: missing
        )
    }
}
