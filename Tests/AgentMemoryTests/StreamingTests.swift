import Foundation
import Testing
@testable import AgentMemory

@Suite struct StreamingTests {
    private func client(_ http: MockHTTPClient) throws -> AgentMemory {
        let transport = try AgentMemoryTransport(endpoint: "https://api.memory.test", apiKey: "k", client: http, sleeper: { _ in })
        return AgentMemory(context: "ctx", transport: transport)
    }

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

    @Test func chatStreamReadsTheDeltaOfTextFrames() async throws {
        let http = MockHTTPClient()
        http.enqueue(.text("""
        event: meta
        data: {"sessionId":"session:s1","traceId":"trace:t1"}

        event: chunk
        data: {"text":"Hel"}

        event: chunk
        data: {"text":"lo"}

        event: done
        data: {"reply":"Hello","sessionId":"session:s1"}


        """))
        var deltas: [String] = []
        for try await chunk in try await client(http).chatStream("hi") {
            deltas.append(chunk.delta)
        }
        #expect(deltas == ["", "Hel", "lo", ""])
    }

    private func chunks(of body: String) async throws -> [ChatChunk] {
        let http = MockHTTPClient()
        http.enqueue(.text(body))
        var out: [ChatChunk] = []
        for try await chunk in try await client(http).chatStream("hi") {
            out.append(chunk)
        }
        return out
    }

    static let bodiesWithFramesAfterDone: [String] = [
        "data: {\"delta\":\"a\"}\n\nevent: done\ndata: {}\n\ndata: {\"delta\":\"zzz\"}\n\n",
        "data: {\"delta\":\"a\"}\n\ndata: {\"done\":true}\n\ndata: {\"delta\":\"zzz\"}\n\n",
        "data: {\"delta\":\"a\"}\n\ndata: [DONE]\n\ndata: {\"delta\":\"zzz\"}\n\n"
    ]

    @Test(arguments: bodiesWithFramesAfterDone)
    func chatStreamEndsAtTheDoneFrame(body: String) async throws {
        let chunks = try await chunks(of: body)
        #expect(chunks.map(\.delta) == ["a", ""])
        #expect(chunks.map(\.done) == [false, true])
    }

    static let bodiesEndingInAnIncompleteFrame: [String] = [
        "data: {\"delta\":\"a\"}\n\ndata: {\"delta\":\"b",
        "data: {\"delta\":\"a\"}\n\ndata: {\"delta\":\"b\"}",
        "data: {\"delta\":\"a\"}\n\ndata: {\"delta\":\"b\"}\n",
        "data: {\"delta\":\"a\"}\r\n\r\nevent: done\r\ndata: {}\r\n"
    ]

    @Test(arguments: bodiesEndingInAnIncompleteFrame)
    func chatStreamDropsAFrameTheBodyEndsInside(body: String) async throws {
        let chunks = try await chunks(of: body)
        #expect(chunks.map(\.delta) == ["a"])
    }

    static let errorFrames: [(frame: String, detail: String)] = [
        ("event: error\ndata: {\"error\":\"provider timed out\"}", "provider timed out"),
        ("data: {\"error\":\"quota exhausted\"}", "quota exhausted"),
        ("event: error\ndata: not json", "The server ended the stream with an error.")
    ]

    @Test(arguments: errorFrames)
    func chatStreamThrowsAnErrorFrame(frame: String, detail: String) async throws {
        let http = MockHTTPClient()
        http.enqueue(.text("event: chunk\ndata: {\"text\":\"Hel\"}\n\n\(frame)\n\nevent: chunk\ndata: {\"text\":\"lo\"}\n\n"))
        var deltas: [String] = []
        do {
            for try await chunk in try await client(http).chatStream("hi") {
                deltas.append(chunk.delta)
            }
            Issue.record("the stream ended without an error")
        } catch let error as AgentMemoryError {
            #expect(error.kind == .stream)
            #expect(error.isStream)
            #expect(error.status == 0)
            #expect(error.title == "Chat stream failed")
            #expect(error.detail == detail)
        }
        #expect(deltas == ["Hel"])
    }
}
