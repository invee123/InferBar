import Foundation
import Testing
@testable import InferBarCore

@Suite struct PipeLineReaderTests {

    /// Feeds `chunks` through a real pipe and returns the lines delivered before EOF.
    private func read(_ chunks: [Data], onPartialInput: (() -> Void)? = nil) -> [String] {
        let pipe = Pipe()
        let lines = Box<[String]>([])
        let done = DispatchSemaphore(value: 0)
        let reader = PipeLineReader(file: pipe.fileHandleForReading)
        // A newline that arrives after its object was already delivered yields an
        // empty line, which the monitor ignores; so does this helper.
        reader.onLine = { line in
            if !line.isEmpty { lines.mutate { $0.append(line) } }
        }
        reader.onPartialInput = onPartialInput
        reader.onEOF = { done.signal() }
        reader.start()
        for chunk in chunks {
            try! pipe.fileHandleForWriting.write(contentsOf: chunk)
            Thread.sleep(forTimeInterval: 0.005)
        }
        try! pipe.fileHandleForWriting.close()
        #expect(done.wait(timeout: .now() + 10) == .success)
        return lines.value
    }

    private func read(_ text: String) -> [String] { read([Data(text.utf8)]) }

    @Test func splitsNewlineDelimitedObjects() {
        #expect(read("{\"a\":1}\n{\"b\":2}\r\n{\"c\":3}\n") == ["{\"a\":1}", "{\"b\":2}", "{\"c\":3}"])
    }

    @Test func reassemblesChunksThatSplitAUTF8Character() {
        let bytes = Array("{\"output\":\"héllo 👋\"}\n".utf8)
        let chunks = bytes.map { Data([$0]) }
        #expect(read(chunks) == ["{\"output\":\"héllo 👋\"}"])
    }

    @Test func keepsRawNewlinesInsideQuotedStrings() {
        let line = "{\"input\":\"first\nsecond\",\"n\":1}"
        #expect(read(line + "\n") == [line])
    }

    @Test func escapedQuotesDoNotEndAString() {
        let line = "{\"input\":\"say \\\"}\\n\\\" then\n}\"}"
        #expect(read(line + "\n") == [line])
    }

    @Test func completesAnObjectThatHasNoTrailingNewline() {
        #expect(read("{\"a\":{\"b\":1}}") == ["{\"a\":{\"b\":1}}"])
    }

    @Test func discardsAnIncompleteTail() {
        #expect(read("{\"a\":1}\n{\"b\":") == ["{\"a\":1}"])
    }

    @Test func signalsAPartialInputEventOncePerLine() {
        let signals = Box(0)
        let head = "{\"data\":{\"type\":\"llm.prediction.input\",\"input\":\""
        let lines = read(
            [Data(head.utf8), Data(repeating: 0x61, count: 40_000), Data("\"}}\n".utf8)],
            onPartialInput: { signals.mutate { $0 += 1 } }
        )
        #expect(signals.value == 1)
        #expect(lines.count == 1)
        #expect(lines.first?.count == head.count + 40_000 + 3)
    }

    @Test func stopWhileBlockedOnReadReturnsPromptly() {
        let pipe = Pipe()
        let reader = PipeLineReader(file: pipe.fileHandleForReading)
        reader.start()
        Thread.sleep(forTimeInterval: 0.05)

        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            reader.stop()
            stopped.signal()
        }
        let result = stopped.wait(timeout: .now() + 3)
        // Unblock the read either way so nothing is left hanging.
        try? pipe.fileHandleForWriting.close()
        #expect(result == .success)
    }
}
