import Foundation

/// Drives `batt` (https://github.com/charlie0129/batt), the optional helper for
/// limits macOS won't set itself: anything below 80%, or any limit at all before
/// macOS 26.4. Its background service runs as root; its CLI doesn't have to.
struct BattClient {

    enum Status: Equatable {
        case running(limit: Int, supported: [Int])
        /// The service is up but only accepts commands from root.
        case restricted
        case stopped
        case notInstalled
    }

    static let homebrew = "/opt/homebrew/bin/brew"
    static let binaries = ["/opt/homebrew/bin/batt", "/usr/local/bin/batt"]
    static let socket = "/var/run/batt.sock"
    static let installationPage = URL(string: "https://charlie0129.github.io/batt/")!

    var run: CommandRunner = runCommand
    var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

    var binary: String? { Self.binaries.first(where: fileExists) }
    var canInstall: Bool { fileExists(Self.homebrew) }

    func status() -> Status {
        guard let binary else { return .notInstalled }
        guard fileExists(Self.socket) else { return .stopped }
        let result = run(binary, ["status", "--json"])
        if result.succeeded, let status = Self.parseStatus(result.output) { return status }
        let text = (result.errorOutput + result.output).lowercased()
        return text.contains("permission denied") ? .restricted : .stopped
    }

    static func parseStatus(_ json: String) -> Status? {
        struct Report: Decodable {
            struct Configuration: Decodable { let upperLimitPercent: Int }
            struct Compatibility: Decodable {
                let chargingControl: Bool?
                let supportedLimits: [Int]?
            }
            let configuration: Configuration
            let compatibility: Compatibility?
        }
        guard let report = try? JSONDecoder().decode(Report.self, from: Data(json.utf8)) else { return nil }
        let compatibility = report.compatibility
        // An empty list means batt accepts anything from 10 to 100.
        let limits = compatibility?.supportedLimits.flatMap { $0.isEmpty ? nil : $0 } ?? Array(10...100)
        return .running(
            limit: report.configuration.upperLimitPercent,
            supported: compatibility?.chargingControl == false ? [] : limits
        )
    }

    func setLimit(_ percent: Int) throws {
        guard let binary else { throw PowerControlError(message: "batt is not installed") }
        let result = run(binary, ["limit", String(percent)])
        guard result.succeeded else { throw PowerControlError(message: result.failureReason) }
    }

    /// Installs batt with Homebrew if it's missing, then starts its service.
    func setUp(progress: (String) -> Void) throws {
        guard canInstall else { throw PowerControlError(message: "Homebrew is needed to install batt") }
        if binary == nil {
            progress("Installing batt…")
            let result = run(Self.homebrew, ["install", "batt"])
            guard result.succeeded else {
                throw PowerControlError(message: "Couldn't install batt: \(result.failureReason)")
            }
        }
        progress("Starting batt…")
        try runAsAdministrator(
            "\(Self.homebrew) services start batt",
            prompt: "InferBar wants to start batt, the background service that sets charge limits below 80%.",
            run: run
        )
        for _ in 0..<20 {
            if case .running = status() { return }
            sleep(0.5)
        }
        throw PowerControlError(message: "batt was started but isn't responding")
    }
}
