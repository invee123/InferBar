import AppKit
import Foundation
import Testing
@testable import InferBarCore

private final class FakeNative: NativeChargeLimiting {
    var current: Int
    init(_ current: Int = 100) { self.current = current }
    func availableLimits() -> [Int] { [80, 85, 90, 95, 100] }
    func limit() -> Int? { current }
    func setLimit(_ percent: Int) throws { current = percent }
}

/// Stands in for every external tool, so no test touches the real settings.
private final class FakeMac: @unchecked Sendable {
    let files: Box<Set<String>>
    let commands = Box<[String]>([])
    let battLimit = Box(100)
    let sleepDisabled = Box(false)
    let adminResult = Box(CommandResult(status: 0))
    /// nil: batt answers normally.
    let battError = Box<String?>(nil)

    init(files: Set<String> = []) { self.files = Box(files) }

    static let batt = "/opt/homebrew/bin/batt"

    func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        commands.mutate { $0.append(([executable] + arguments).joined(separator: " ")) }
        switch (executable, arguments.first) {
        case (Self.batt, "status"):
            if let error = battError.value { return CommandResult(status: 1, errorOutput: error) }
            return CommandResult(status: 0, output: battReport(limit: battLimit.value))
        case (Self.batt, "limit"):
            battLimit.value = Int(arguments[1])!
        case (BattClient.homebrew, "install"):
            files.mutate { $0.insert(Self.batt) }
        case ("/usr/bin/osascript", _):
            guard adminResult.value.succeeded else { return adminResult.value }
            if arguments[1].contains("services start batt") { files.mutate { $0.insert(BattClient.socket) } }
            if arguments[1].contains("disablesleep 1") { sleepDisabled.value = true }
            if arguments[1].contains("disablesleep 0") { sleepDisabled.value = false }
        default:
            break
        }
        return CommandResult(status: 0)
    }

    var client: BattClient {
        BattClient(run: run, fileExists: { self.files.value.contains($0) }, sleep: { _ in })
    }

    var lid: LidSleep {
        LidSleep(properties: { ["AppleClamshellState": false, "SleepDisabled": self.sleepDisabled.value] }, run: run)
    }

    func controller(
        native: FakeNative?, device: MacDevice = MacDevice(name: "MacBook Pro", hasBattery: true), lid: LidSleep? = nil
    ) -> PowerController {
        PowerController(device: { device }, native: { native }, batt: client, lid: lid ?? self.lid)
    }
}

/// The parts of `batt status --json` (v0.10.0) that InferBar reads, plus some it ignores.
private func battReport(limit: Int, supported: String = "") -> String {
    """
    {"charging": {"pluggedIn": true}, "battery": {"state": "charging", "timeToLimitMinutes": null},
     "configuration": {"enabled": true, "upperLimitPercent": \(limit), "lowerLimitPercent": 58},
     "compatibility": {"chargingControl": true, "chargeControlMode": "native"\(supported)}}
    """
}

@Suite struct BattClientTests {

    @Test func readsTheLimitAndWhatThisMacSupports() {
        #expect(BattClient.parseStatus(battReport(limit: 60)) == .running(limit: 60, supported: Array(10...100)))
        #expect(BattClient.parseStatus(battReport(limit: 80, supported: #", "supportedLimits": [80, 100]"#))
                == .running(limit: 80, supported: [80, 100]))
        #expect(BattClient.parseStatus("Error: batt daemon is not running") == nil)
    }

    @Test func tellsApartEveryWayBattCanBeUnavailable() {
        #expect(FakeMac().client.status() == .notInstalled)
        #expect(FakeMac(files: [FakeMac.batt]).client.status() == .stopped)

        let mac = FakeMac(files: [FakeMac.batt, BattClient.socket])
        mac.battError.value = "Error: daemon not running"
        #expect(mac.client.status() == .stopped)
        mac.battError.value = "Error: dial unix /var/run/batt.sock: connect: permission denied"
        #expect(mac.client.status() == .restricted)
    }
}

@Suite struct AdministratorCommandTests {

    @Test func quotesTheCommandIntoAScriptThatCompiles() throws {
        let source = administratorScript(#"/bin/echo "a\b""#, prompt: #"Say "hi""#)
        #expect(source.contains(#"do shell script "/bin/echo \"a\\b\"" with prompt "Say \"hi\"""#))
        let script = try #require(NSAppleScript(source: source))
        var error: NSDictionary?
        #expect(script.compileAndReturnError(&error))
    }

    @Test func separatesCancellingFromFailing() {
        #expect(throws: AdminCommandError.cancelled) {
            try runAsAdministrator("x", prompt: "y") { _, _ in
                CommandResult(status: 1, errorOutput: "0:5: execution error: Abgebrochen. (-128)")
            }
        }
        #expect(throws: AdminCommandError.failed("no such file")) {
            try runAsAdministrator("x", prompt: "y") { _, _ in
                CommandResult(status: 1, errorOutput: "Error: no such file")
            }
        }
    }

    @Test func drainsLargeOutputFromBothPipes() {
        let result = runCommand("/bin/sh", ["-c", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2; exit 3"])
        #expect(result.status == 3)
        #expect(result.output.utf8.count == 300_000)
        #expect(result.errorOutput.utf8.count == 300_000)
    }
}

@Suite @MainActor struct PowerControllerTests {

    private func settle(_ controller: PowerController, _ action: () -> Void) async {
        await withCheckedContinuation { continuation in
            var finished = false
            controller.onChange = {
                if case .busy = controller.status { return }
                if !finished { finished = true; continuation.resume() }
            }
            action()
        }
    }

    private func loaded(_ controller: PowerController) async throws -> PowerState {
        await settle(controller) { controller.reload() }
        return try #require(controller.state)
    }

    @Test func offersOnlyWhatTheMacSupports() async throws {
        let laptop = try await loaded(FakeMac().controller(native: FakeNative(80)))
        #expect(laptop.chargeLimit == .init(
            current: 80, options: [100, 95, 90, 85, 80], optionsNeedingBatt: [75, 70, 65, 60, 55, 50]
        ))
        #expect(laptop.staysAwakeWithLidClosed == false)

        let desktop = try await loaded(FakeMac().controller(
            native: nil, device: MacDevice(name: "Mac mini", hasBattery: false), lid: LidSleep(properties: { [:] })
        ))
        #expect(!desktop.hasControls)

        // Before macOS 26.4 every limit depends on batt.
        let older = try await loaded(FakeMac().controller(native: nil))
        #expect(older.chargeLimit?.options == [])
        #expect(older.chargeLimit?.optionsNeedingBatt.first == 95)
    }

    @Test func setsSupportedLimitsWithoutBatt() async throws {
        let mac = FakeMac(), native = FakeNative()
        let controller = mac.controller(native: native)
        _ = try await loaded(controller)
        await settle(controller) { controller.setChargeLimit(85) }
        #expect(native.current == 85)
        #expect(controller.state?.chargeLimit?.current == 85)
        #expect(mac.commands.value.isEmpty)
    }

    @Test func installsAndStartsBattForLowerLimits() async throws {
        let mac = FakeMac(files: [BattClient.homebrew]), native = FakeNative()
        let controller = mac.controller(native: native)
        _ = try await loaded(controller)
        await settle(controller) { controller.setChargeLimit(60) }
        #expect(controller.status == .idle)
        #expect(mac.battLimit.value == 60)
        #expect(native.current == 100)
        #expect(mac.commands.value.contains("\(BattClient.homebrew) install batt"))
        #expect(controller.state?.chargeLimit?.current == 60)
        #expect(controller.state?.chargeLimit?.optionsNeedingBatt == [])
    }

    @Test func goesThroughARunningBattSoItDoesNotUndoTheLimit() async throws {
        let mac = FakeMac(files: [FakeMac.batt, BattClient.socket]), native = FakeNative()
        let controller = mac.controller(native: native)
        _ = try await loaded(controller)
        await settle(controller) { controller.setChargeLimit(90) }
        #expect(mac.battLimit.value == 90)
        #expect(native.current == 100)
    }

    @Test func saysSoWhenARootOnlyBattOwnsTheLimit() async throws {
        let mac = FakeMac(files: [BattClient.homebrew, FakeMac.batt, BattClient.socket]), native = FakeNative()
        mac.battError.value = "Error: permission denied"
        let controller = mac.controller(native: native)
        #expect(try await loaded(controller).chargeLimit?.optionsNeedingBatt == [])
        await settle(controller) { controller.setChargeLimit(80) }
        guard case .failed = controller.status else { Issue.record("expected a failure"); return }
        #expect(native.current == 100)

        controller.dismissFailure()
        #expect(controller.status == .idle)
    }

    @Test func leavesTheLimitAloneWhenTheBattPromptIsCancelled() async throws {
        let mac = FakeMac(files: [BattClient.homebrew, FakeMac.batt]), native = FakeNative(80)
        mac.adminResult.value = CommandResult(status: 1, errorOutput: "User canceled. (-128)")
        let controller = mac.controller(native: native)
        _ = try await loaded(controller)
        await settle(controller) { controller.setChargeLimit(60) }
        #expect(controller.status == .idle)
        #expect(controller.state?.chargeLimit?.current == 80)
        #expect(!mac.commands.value.contains { $0.contains("install") || $0.contains("batt limit") })
    }

    @Test func togglesLidSleepAndReportsWhatIsReallyInForce() async throws {
        let mac = FakeMac()
        let controller = mac.controller(native: FakeNative())
        _ = try await loaded(controller)
        await settle(controller) { controller.setStaysAwakeWithLidClosed(true) }
        #expect(controller.state?.staysAwakeWithLidClosed == true)

        mac.adminResult.value = CommandResult(status: 1, errorOutput: "Error: not allowed")
        await settle(controller) { controller.setStaysAwakeWithLidClosed(false) }
        #expect(controller.state?.staysAwakeWithLidClosed == true)
        #expect(controller.status == .failed("not allowed"))
    }
}

@Suite @MainActor struct PowerCardTests {

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private let state = PowerState(
        deviceName: "MacBook Pro",
        chargeLimit: .init(current: 83, options: [100, 80], optionsNeedingBatt: [75]),
        staysAwakeWithLidClosed: true
    )

    @Test func showsTheLimitInForceEvenWhenItIsNotAMenuOption() throws {
        let card = PowerCardView()
        card.configure(state: state, status: .idle)
        let popUp = try #require(find(NSPopUpButton.self, in: card))
        #expect(popUp.titleOfSelectedItem == "83%")
        #expect(popUp.itemTitles == ["100% (no limit)", "83%", "80%", "Needs batt", "75%"])
        #expect(find(NSSwitch.self, in: card)?.state == .on)
    }

    @Test func reportsChoicesAndLocksWhileBusy() throws {
        let card = PowerCardView()
        var chosen: [Int] = []
        card.onSetChargeLimit = { chosen.append($0) }
        card.configure(state: state, status: .idle)
        let popUp = try #require(find(NSPopUpButton.self, in: card))
        for tag in [83, 75] {
            popUp.selectItem(withTag: tag)
            popUp.sendAction(popUp.action, to: popUp.target)
        }
        #expect(chosen == [75]) // 83 is already in force

        card.configure(state: state, status: .busy("Setting limit…"))
        #expect(!popUp.isEnabled)
        #expect(popUp.titleOfSelectedItem == "83%")
    }

    @Test func appearsInThePopoverOnlyWhenThereIsSomethingToControl() {
        let controller = PopoverContentViewController()
        controller.update(snapshot: [:], isStale: true)
        let empty = controller.preferredContentSize.height
        controller.updatePower(state: state, status: .idle)
        #expect(controller.preferredContentSize.height > empty)
        controller.updatePower(
            state: PowerState(deviceName: "Mac mini", chargeLimit: nil, staysAwakeWithLidClosed: nil), status: .idle
        )
        #expect(controller.preferredContentSize.height == empty)
    }
}
