import Foundation
import IOKit

/// What this Mac is, as far as the power controls care.
struct MacDevice: Equatable {
    /// Marketing name, e.g. "MacBook Pro (16-inch, 2021)".
    var name: String
    var hasBattery: Bool

    static func current() -> MacDevice {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { if battery != 0 { IOObjectRelease(battery) } }
        return MacDevice(
            name: productName() ?? sysctlString("hw.model") ?? "Mac",
            hasBattery: battery != 0
        )
    }

    private static func productName() -> String? {
        let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard product != 0 else { return nil }
        defer { IOObjectRelease(product) }
        let property = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, kCFAllocatorDefault, 0)
        guard let data = property?.takeRetainedValue() as? Data else { return nil }
        let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        return name.isEmpty ? nil : name
    }
}
