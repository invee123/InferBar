import Foundation
import ObjectiveC

struct PowerControlError: Error, Equatable {
    let message: String
}

protocol NativeChargeLimiting {
    /// Limits macOS accepts, ascending. 100 means no limit.
    func availableLimits() -> [Int]
    func limit() -> Int?
    func setLimit(_ percent: Int) throws
}

/// The charge limit behind System Settings → Battery (macOS 26.4 and later),
/// which needs neither root nor a background service. Apple ships no public API
/// for it, so every selector is checked first and a missing one simply means
/// "unsupported". macOS itself rejects values below 80%.
final class NativeChargeLimit: NativeChargeLimiting {

    private typealias Init = @convention(c) (Unmanaged<AnyObject>, Selector, NSString) -> Unmanaged<AnyObject>?
    private typealias GetFlag = @convention(c) (AnyObject, Selector) -> Bool
    private typealias GetLimits = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Unmanaged<AnyObject>?
    private typealias GetLimit = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> UInt8
    private typealias SetLimit = @convention(c) (AnyObject, Selector, UInt8, AutoreleasingUnsafeMutablePointer<NSError?>) -> Bool

    private static let initSelector = NSSelectorFromString("initWithClientName:")
    private static let supportedSelector = NSSelectorFromString("isMCLSupported")
    private static let limitsSelector = NSSelectorFromString("availableChargeLimitsWithError:")
    private static let getSelector = NSSelectorFromString("getMCLLimitWithError:")
    private static let setSelector = NSSelectorFromString("setMCLLimit:error:")

    private let client: NSObject

    /// nil when this macOS version or this Mac has no built-in charge limit.
    init?() {
        let framework = "/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI"
        let selectors = [
            Self.initSelector, Self.supportedSelector, Self.limitsSelector,
            Self.getSelector, Self.setSelector
        ]
        guard dlopen(framework, RTLD_NOW) != nil,
              let type = NSClassFromString("PowerUISmartChargeClient") as? NSObject.Type,
              selectors.allSatisfy({ type.instancesRespond(to: $0) }),
              let allocated = (type as AnyObject).perform(NSSelectorFromString("alloc")),
              let initialize = class_getMethodImplementation(type, Self.initSelector),
              // `init` consumes the +1 from `alloc` and hands back its own.
              let client = unsafeBitCast(initialize, to: Init.self)(
                  allocated, Self.initSelector, "InferBar"
              )?.takeRetainedValue() as? NSObject
        else { return nil }
        self.client = client

        let isSupported = unsafeBitCast(client.method(for: Self.supportedSelector), to: GetFlag.self)
        guard isSupported(client, Self.supportedSelector) else { return nil }
    }

    func availableLimits() -> [Int] {
        let call = unsafeBitCast(client.method(for: Self.limitsSelector), to: GetLimits.self)
        let limits = call(client, Self.limitsSelector, nil)?.takeUnretainedValue() as? [NSNumber]
        return (limits ?? []).map(\.intValue).sorted()
    }

    func limit() -> Int? {
        let call = unsafeBitCast(client.method(for: Self.getSelector), to: GetLimit.self)
        var error: NSError?
        let value = call(client, Self.getSelector, &error)
        return error == nil && (1...100).contains(value) ? Int(value) : nil
    }

    func setLimit(_ percent: Int) throws {
        guard let value = UInt8(exactly: percent) else {
            throw PowerControlError(message: "\(percent)% is not a valid limit")
        }
        let call = unsafeBitCast(client.method(for: Self.setSelector), to: SetLimit.self)
        var error: NSError?
        guard call(client, Self.setSelector, value, &error) else {
            throw PowerControlError(message: "macOS refused a \(percent)% limit")
        }
    }
}
