import Foundation
import Testing
@testable import AgentMemory

@Suite struct StreamingTests {
    private func lines(of text: String) async throws -> [String] {
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in Array(text.utf8) { continuation.yield(byte) }
            continuation.finish()
        }
        var out: [String] = []
        try await forEachLine(of: bytes) { out.append($0) }
        return out
    }

    @Test func lineReaderKeepsBlankLinesAndSplitsOnlyOnNewline() async throws {
        let text = "event: meta\ndata: {}\n\ndata: {\"text\":\"a\u{2028}b\"}\r\n\r\ndata: tail"
        let expected: [String] = ["event: meta", "data: {}", "", "data: {\"text\":\"a\u{2028}b\"}", "", "data: tail"]
        #expect(try await lines(of: text) == expected)
    }

    @Test(.timeLimit(.minutes(1)))
    func lineReaderPassesEachLineOnBeforeTheBodyEnds() async throws {
        let (bytes, input) = AsyncStream<UInt8>.makeStream()
        let (lines, output) = AsyncStream<String>.makeStream()
        let reader = Task {
            try await forEachLine(of: bytes) { output.yield($0) }
            output.finish()
        }
        for byte in Array("data: {}\n\n".utf8) { input.yield(byte) }
        var received = lines.makeAsyncIterator()
        #expect(await received.next() == "data: {}")
        #expect(await received.next() == "")
        input.finish()
        #expect(await received.next() == nil)
        try await reader.value
    }
}
