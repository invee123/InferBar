import Foundation
import Darwin
import Testing
@testable import InferBarCore

@Suite struct PIDFileTrackerTests {

    private let arguments = LMStudioStreamMonitor.streamArguments

    private func info(
        pid: pid_t = 4242,
        parentPID: pid_t = 1,
        uid: uid_t = 501,
        start: UInt64 = 1000,
        path: String = "/Users/x/.lmstudio/bin/lms",
        argv: [String]? = nil
    ) -> TrackedProcessInfo {
        TrackedProcessInfo(
            pid: pid, parentPID: parentPID, uid: uid,
            startTimeSec: start, startTimeUsec: 7,
            executablePath: path,
            arguments: argv ?? ([path] + arguments)
        )
    }

    /// Records `recorded`, then reaps while the PID now looks like `live`.
    private func reap(recorded: TrackedProcessInfo, live: TrackedProcessInfo?) throws -> [pid_t] {
        try withTempDirectory { dir in
            let current = Box<TrackedProcessInfo?>(recorded)
            let signaled = Box<[pid_t]>([])
            let file = dir.appendingPathComponent("lms_stream.pid")
            let tracker = PIDFileTracker(
                pidFileURL: file,
                expectedExecutableName: "lms",
                expectedArguments: arguments,
                currentPID: { 99 },
                currentUID: { 501 },
                inspectProcess: { _ in current.value },
                sendSignal: { pid, _ in signaled.mutate { $0.append(pid) }; return 0 }
            )
            tracker.record(pid: recorded.pid)
            #expect(tracker.readRecord()?.pid == recorded.pid)
            current.value = live
            tracker.reapOrphanIfMatching()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            return signaled.value
        }
    }

    @Test func signalsAVerifiedOrphan() throws {
        #expect(try reap(recorded: info(), live: info()) == [4242])
    }

    @Test func leavesAChildOfALiveParentAlone() throws {
        // e.g. a second InferBar instance's stream, or a user's own terminal.
        #expect(try reap(recorded: info(parentPID: 500), live: info(parentPID: 500)) == [])
    }

    @Test func ignoresReusedPIDs() throws {
        #expect(try reap(recorded: info(), live: info(start: 2000)) == [])
        #expect(try reap(recorded: info(), live: info(uid: 0)) == [])
        #expect(try reap(recorded: info(), live: info(path: "/bin/zsh", argv: ["-zsh"])) == [])
        // Same arguments, different program.
        let impostor = info(path: "/usr/bin/other", argv: ["/usr/bin/other"] + arguments)
        #expect(try reap(recorded: info(), live: impostor) == [])
        #expect(try reap(recorded: info(), live: nil) == [])
    }

    @Test func ignoresAnLmsRunningADifferentCommand() throws {
        let other = info(argv: ["/Users/x/.lmstudio/bin/lms", "log", "stream"])
        #expect(try reap(recorded: info(), live: other) == [])
    }

    @Test func clearOnlyRemovesTheExpectedPID() throws {
        try withTempDirectory { dir in
            let tracker = PIDFileTracker(
                pidFileURL: dir.appendingPathComponent("p.pid"),
                expectedExecutableName: "lms",
                expectedArguments: arguments,
                inspectProcess: { _ in nil }
            )
            tracker.record(pid: 4242)
            tracker.clear(expectedPID: 1111)
            #expect(tracker.readRecord()?.pid == 4242)
            tracker.clear(expectedPID: 4242)
            #expect(tracker.readRecord() == nil)
        }
    }

    @Test func parsesProcArgs2() throws {
        var data = Data()
        withUnsafeBytes(of: Int32(3)) { data.append(contentsOf: $0) }
        data.append(contentsOf: Array("/bin/lms\0\0\0\0lms\0log\0stream\0HOME=/x\0".utf8))
        let parsed = try #require(PIDFileTracker.parseProcArgs2(data))
        #expect(parsed.execPath == "/bin/lms")
        #expect(parsed.arguments == ["lms", "log", "stream"])
        #expect(PIDFileTracker.parseProcArgs2(Data([1, 0])) == nil)
    }

    /// End to end against real processes: only the reparented one is signaled.
    @Test func reapsARealOrphanButNotARealChild() throws {
        try withTempDirectory { dir in
            func tracker(_ name: String) -> PIDFileTracker {
                PIDFileTracker(
                    pidFileURL: dir.appendingPathComponent(name),
                    expectedExecutableName: "sleep",
                    expectedArguments: ["37"]
                )
            }

            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["37"]
            try child.run()
            defer { child.terminate(); child.waitUntilExit() }

            let owned = tracker("child.pid")
            owned.record(pid: child.processIdentifier)
            #expect(!owned.reapOrphanIfMatching())
            #expect(child.isRunning)

            // The shell exits immediately, leaving its background sleep to launchd.
            let shell = Process()
            let out = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "/bin/sleep 37 >/dev/null 2>&1 & echo $!"]
            shell.standardOutput = out
            try shell.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            let orphan = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            defer { if PIDFileTracker.inspectLiveProcess(orphan)?.arguments.last == "37" { kill(orphan, SIGKILL) } }

            #expect(waitUntil { PIDFileTracker.inspectLiveProcess(orphan)?.arguments == ["/bin/sleep", "37"] })
            #expect(waitUntil { PIDFileTracker.inspectLiveProcess(orphan)?.parentPID == 1 })

            let stale = tracker("orphan.pid")
            stale.record(pid: orphan)
            #expect(stale.reapOrphanIfMatching())
            #expect(waitUntil { kill(orphan, 0) != 0 })
        }
    }
}
