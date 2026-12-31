import Foundation

struct CommandResult: Equatable {
    var status: Int32
    var output: String = ""
    var errorOutput: String = ""

    var succeeded: Bool { status == 0 }

    /// The first line worth showing to the user, without its "Error:" prefix.
    var failureReason: String {
        let lines = (errorOutput + "\n" + output)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let line = lines.first { $0.hasPrefix("Error:") } ?? lines.first ?? "exit code \(status)"
        return line.hasPrefix("Error:")
            ? line.dropFirst("Error:".count).trimmingCharacters(in: .whitespaces)
            : line
    }
}

/// Runs a tool to completion. Blocking — call it off the main thread.
typealias CommandRunner = (_ executable: String, _ arguments: [String]) -> CommandResult

func runCommand(_ executable: String, _ arguments: [String]) -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let output = Pipe(), errorOutput = Pipe()
    process.standardOutput = output
    process.standardError = errorOutput
    do {
        try process.run()
    } catch {
        return CommandResult(status: -1, errorOutput: error.localizedDescription)
    }

    // Drain both pipes at once: a full one would block the tool forever.
    var errorData = Data()
    let group = DispatchGroup()
    DispatchQueue.global(qos: .userInitiated).async(group: group) {
        errorData = errorOutput.fileHandleForReading.readDataToEndOfFile()
    }
    let outputData = output.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    return CommandResult(
        status: process.terminationStatus,
        output: String(decoding: outputData, as: UTF8.self),
        errorOutput: String(decoding: errorData, as: UTF8.self)
    )
}

// MARK: - Administrator commands

enum AdminCommandError: Error, Equatable {
    case cancelled
    case failed(String)
}

/// Runs `command` as root after macOS shows its own administrator prompt.
/// InferBar never sees the password and keeps no privileges afterwards.
func runAsAdministrator(_ command: String, prompt: String, run: CommandRunner) throws {
    let result = run("/usr/bin/osascript", ["-e", administratorScript(command, prompt: prompt)])
    guard !result.succeeded else { return }
    // -128 is AppleScript's userCanceledErr; the text around it is localized.
    if result.errorOutput.contains("(-128)") { throw AdminCommandError.cancelled }
    throw AdminCommandError.failed(result.failureReason)
}

func administratorScript(_ command: String, prompt: String) -> String {
    func quoted(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
    return "do shell script \(quoted(command)) with prompt \(quoted(prompt)) with administrator privileges"
}
