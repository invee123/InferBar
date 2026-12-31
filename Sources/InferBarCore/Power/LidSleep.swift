import Foundation
import IOKit

/// Whether macOS sleep is switched off system-wide (`pmset disablesleep`), the
/// only setting that reliably keeps a MacBook running with its lid closed.
/// Reading it is free; changing it needs an administrator.
///
/// The kernel's unprivileged clamshell switch looks like a way round the prompt,
/// but powerd shares that bit and clears it whenever a display is reconfigured —
/// with the lid shut, the Mac then goes straight to sleep.
struct LidSleep {

    var properties: () -> [String: Any] = Self.rootDomainProperties
    var run: CommandRunner = runCommand

    /// nil on Macs without a lid.
    func isDisabled() -> Bool? {
        let properties = properties()
        guard properties["AppleClamshellState"] != nil else { return nil }
        return (properties["SleepDisabled"] as? NSNumber)?.boolValue ?? false
    }

    func setDisabled(_ disabled: Bool) throws {
        try runAsAdministrator(
            "/usr/bin/pmset -a disablesleep \(disabled ? 1 : 0)",
            prompt: disabled
                ? "InferBar wants to keep this Mac awake when the lid is closed."
                : "InferBar wants to let this Mac sleep when the lid is closed.",
            run: run
        )
        guard isDisabled() == disabled else {
            throw PowerControlError(message: "macOS didn't change the sleep setting")
        }
    }

    private static func rootDomainProperties() -> [String: Any] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return [:] }
        defer { IOObjectRelease(service) }
        var result: [String: Any] = [:]
        for key in ["AppleClamshellState", "SleepDisabled"] {
            result[key] = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue()
        }
        return result
    }
}
