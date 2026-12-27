import Foundation
import Darwin

struct TrackedProcessInfo: Equatable {
    let pid: pid_t
    let parentPID: pid_t
    let uid: uid_t
    let startTimeSec: UInt64
    let startTimeUsec: UInt64
    let executablePath: String
    let arguments: [String]
}

struct TrackedPIDRecord: Codable, Equatable {
    let pid: pid_t
    let startTimeSec: UInt64?
    let startTimeUsec: UInt64?
    let expectedArguments: [String]
}

/// Safely tracks a single child subprocess via a PID file in `~/Library/Caches/InferBar/`.
/// Before sending `SIGTERM` to an orphaned PID from a previous crash/kill, verifies
/// that it was reparented to launchd, plus UID, process start time (defeating PID
/// reuse), executable name, and argv, so unrelated user terminals, another running
/// InferBar's stream, or any other process is never signaled.
final class PIDFileTracker {

    let pidFileURL: URL
    let expectedExecutableName: String
    let expectedArguments: [String]

    private let currentPID: () -> pid_t
    private let currentUID: () -> uid_t
    private let inspectProcess: (pid_t) -> TrackedProcessInfo?
    private let sendSignal: (pid_t, Int32) -> Int32

    init(
        pidFileURL: URL,
        expectedExecutableName: String,
        expectedArguments: [String],
        currentPID: @escaping () -> pid_t = { getpid() },
        currentUID: @escaping () -> uid_t = { getuid() },
        inspectProcess: @escaping (pid_t) -> TrackedProcessInfo? = PIDFileTracker.inspectLiveProcess,
        sendSignal: @escaping (pid_t, Int32) -> Int32 = { kill($0, $1) }
    ) {
        self.pidFileURL = pidFileURL
        self.expectedExecutableName = expectedExecutableName
        self.expectedArguments = expectedArguments
        self.currentPID = currentPID
        self.currentUID = currentUID
        self.inspectProcess = inspectProcess
        self.sendSignal = sendSignal
    }

    /// Atomically persists the spawned child's PID and kernel start time.
    func record(pid: pid_t) {
        guard pid > 1 else { return }
        let live = inspectProcess(pid)
        let record = TrackedPIDRecord(
            pid: pid,
            startTimeSec: live?.startTimeSec,
            startTimeUsec: live?.startTimeUsec,
            expectedArguments: expectedArguments
        )
        guard let data = try? JSONEncoder().encode(record) else { return }

        let dir = pidFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = URL(fileURLWithPath: pidFileURL.path + ".tmp", isDirectory: false)
        do {
            try data.write(to: tmpURL, options: .atomic)
            _ = try FileManager.default.replaceItemAt(pidFileURL, withItemAt: tmpURL)
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    /// Reads the PID file; if it points to a still-running orphan matching our
    /// spawned executable, arguments, UID, and start time, sends `SIGTERM`.
    /// Always removes a consumed or stale PID file.
    /// Returns `true` if a verified orphan was signaled.
    @discardableResult
    func reapOrphanIfMatching() -> Bool {
        guard let record = readRecord() else {
            removePIDFile()
            return false
        }

        let selfPID = currentPID()
        guard record.pid > 1, record.pid != selfPID else {
            removePIDFile()
            return false
        }

        guard let live = inspectProcess(record.pid) else {
            removePIDFile()
            return false
        }

        let matches = Self.matchesExpectedProcess(
            live: live,
            record: record,
            expectedUID: currentUID(),
            expectedExecutableName: expectedExecutableName
        )

        removePIDFile()
        guard matches else { return false }

        _ = sendSignal(record.pid, SIGTERM)
        return true
    }

    /// Removes the PID file if `expectedPID` is nil or matches the recorded PID.
    func clear(expectedPID: pid_t? = nil) {
        if let expectedPID {
            guard let record = readRecord(), record.pid == expectedPID else { return }
        }
        removePIDFile()
    }

    func readRecord() -> TrackedPIDRecord? {
        guard let data = try? Data(contentsOf: pidFileURL) else { return nil }
        if let decoded = try? JSONDecoder().decode(TrackedPIDRecord.self, from: data) {
            return decoded
        }
        // Fallback for a plain-integer PID file.
        if let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = pid_t(text) {
            return TrackedPIDRecord(
                pid: pid,
                startTimeSec: nil,
                startTimeUsec: nil,
                expectedArguments: expectedArguments
            )
        }
        return nil
    }

    private func removePIDFile() {
        try? FileManager.default.removeItem(at: pidFileURL)
    }

    // MARK: - Verification & Darwin process inspection

    static func matchesExpectedProcess(
        live: TrackedProcessInfo,
        record: TrackedPIDRecord,
        expectedUID: uid_t,
        expectedExecutableName: String
    ) -> Bool {
        // A live parent means someone still owns this process.
        guard live.parentPID == 1 else { return false }
        guard live.uid == expectedUID else { return false }

        if let recSec = record.startTimeSec, let recUsec = record.startTimeUsec {
            guard live.startTimeSec == recSec, live.startTimeUsec == recUsec else {
                return false
            }
        }

        let execBase = URL(fileURLWithPath: live.executablePath).lastPathComponent
        let argvMatchesExec = live.arguments.prefix(2).contains { arg in
            URL(fileURLWithPath: arg).lastPathComponent == expectedExecutableName
        }
        guard execBase == expectedExecutableName || argvMatchesExec else {
            return false
        }

        let required = record.expectedArguments
        guard !required.isEmpty else { return true }
        var searchIdx = 0
        for req in required {
            var found = false
            while searchIdx < live.arguments.count {
                let current = live.arguments[searchIdx]
                searchIdx += 1
                if current == req {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }

    static func inspectLiveProcess(_ pid: pid_t) -> TrackedProcessInfo? {
        guard pid > 1 else { return nil }

        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize else {
            return nil
        }

        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let pidPath = pathLen > 0 ? String(cString: pathBuf) : ""

        let procArgs = readProcArgs2(pid: pid)
        let executablePath = !pidPath.isEmpty ? pidPath : (procArgs?.execPath ?? "")
        let arguments = procArgs?.arguments ?? []

        return TrackedProcessInfo(
            pid: pid,
            parentPID: pid_t(bitPattern: bsdInfo.pbi_ppid),
            uid: bsdInfo.pbi_uid,
            startTimeSec: bsdInfo.pbi_start_tvsec,
            startTimeUsec: bsdInfo.pbi_start_tvusec,
            executablePath: executablePath,
            arguments: arguments
        )
    }

    static func readProcArgs2(pid: pid_t) -> (execPath: String, arguments: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buf, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }
        return parseProcArgs2(Data(buf.prefix(size)))
    }

    /// Parses macOS `KERN_PROCARGS2` raw bytes:
    /// `[Int32 argc][exec_path\0][\0 padding][argv[0]\0]...[argv[argc-1]\0][envp...]`.
    static func parseProcArgs2(_ data: Data) -> (execPath: String, arguments: [String])? {
        let intSize = MemoryLayout<Int32>.size
        guard data.count > intSize else { return nil }

        let argc: Int32 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc >= 0, argc < 10_000 else { return nil }

        var idx = data.startIndex + intSize
        guard let execEnd = data[idx...].firstIndex(of: 0) else { return nil }
        let execPath = String(decoding: data[idx..<execEnd], as: UTF8.self)
        idx = execEnd

        while idx < data.endIndex, data[idx] == 0 {
            idx += 1
        }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        while args.count < Int(argc), idx < data.endIndex {
            let argEnd = data[idx...].firstIndex(of: 0) ?? data.endIndex
            args.append(String(decoding: data[idx..<argEnd], as: UTF8.self))
            idx = argEnd < data.endIndex ? argEnd + 1 : data.endIndex
        }

        return (execPath, args)
    }
}
