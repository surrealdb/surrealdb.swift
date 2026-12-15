import Foundation
import Testing
@testable import AgentMemory

/// Collects the waits a transport asks its sleeper for.
actor RecordedDelays {
    private(set) var values: [TimeInterval] = []

    func append(_ value: TimeInterval) {
        values.append(value)
    }
}

@Suite struct RetryTests {
    private func transport(
        _ http: MockHTTPClient,
        maxRetries: Int = AgentMemoryTransport.defaultMaxRetries,
        delays: RecordedDelays = RecordedDelays()
    ) throws -> AgentMemoryTransport {
        try AgentMemoryTransport(
            endpoint: "https://api.memory.test",
            apiKey: "k",
            maxRetries: maxRetries,
            client: http,
            sleeper: { await delays.append($0) }
        )
    }

    @Test func retriesPastTheBackoffScheduleWaitOneSecond() async throws {
        let http = MockHTTPClient()
        for _ in 0..<6 {
            http.enqueue(.json(["message": "down"], status: 503))
        }
        let delays = RecordedDelays()
        let transport = try transport(http, maxRetries: 5, delays: delays)
        await #expect(throws: AgentMemoryError.self) {
            try await transport.request(method: "GET", path: "/api/v1/ctx/traces")
        }
        #expect(http.callCount == 6)
        #expect(await delays.values == [0.25, 0.5, 1.0, 1.0, 1.0])
    }

    @Test func aTimeoutIsReportedAndNotRetried() async throws {
        let http = MockHTTPClient()
        for _ in 0..<4 {
            http.enqueue(.failure(URLError(.timedOut)))
        }
        let delays = RecordedDelays()
        let transport = try transport(http, delays: delays)
        do {
            _ = try await transport.request(method: "GET", path: "/api/v1/ctx/traces", timeoutOverride: 2)
            Issue.record("the request succeeded")
        } catch let error as AgentMemoryError {
            #expect(error.kind == .base)
            #expect(error.status == 0)
            #expect(error.title == "Request timed out")
            #expect(error.detail == "Exceeded 2000ms")
        }
        #expect(http.callCount == 1)
        #expect(await delays.values.isEmpty)
    }

    /// Waits until `http` has recorded `count` requests.
    private func waitForCalls(_ http: MockHTTPClient, _ count: Int) async throws {
        while http.callCount < count {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingARequestThrowsCancellationError() async throws {
        let http = MockHTTPClient()
        http.enqueue(.hang)
        let transport = try transport(http)
        let task = Task {
            _ = try await transport.request(method: "GET", path: "/api/v1/ctx/traces")
        }
        try await waitForCalls(http, 1)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(http.callCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingDuringABackoffEndsTheRetries() async throws {
        let http = MockHTTPClient()
        http.enqueue(.json(["message": "down"], status: 503))
        let transport = try AgentMemoryTransport(
            endpoint: "https://api.memory.test",
            apiKey: "k",
            client: http,
            sleeper: { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) }
        )
        let task = Task {
            _ = try await transport.request(method: "POST", path: "/api/v1/ctx/facts", jsonBody: Data("{}".utf8), idempotent: true)
        }
        try await waitForCalls(http, 1)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(http.callCount == 1)
    }

    @Test func readsSentAsPostAreRetried() async throws {
        typealias Read = (name: String, call: @Sendable (AgentMemory) async throws -> Void)
        let reads: [Read] = [
            ("recall", { _ = try await $0.recall("q") }),
            ("context", { _ = try await $0.context("q") }),
            ("session context", {
                let session = AgentMemorySession(transport: $0.transport, contextId: "ctx", info: SessionInfo(id: "session:s1"))
                _ = try await session.context("q")
            }),
            ("documents.query", { _ = try await $0.documents.query("q") }),
            ("keywords.search", { _ = try await $0.documents.keywords.search("q") })
        ]
        for read in reads {
            let http = MockHTTPClient()
            http.enqueue(.failure(URLError(.networkConnectionLost)))
            for _ in 0..<3 {
                http.enqueue(.json(["message": "down"], status: 503))
            }
            let memory = AgentMemory(context: "ctx", transport: try transport(http))
            await #expect(throws: AgentMemoryError.self, "\(read.name)") { try await read.call(memory) }
            #expect(http.callCount == 4, "\(read.name)")
            #expect(http.recorded.allSatisfy { $0.method == "POST" }, "\(read.name)")
        }
    }

    @Test func waitsConvertToNanosecondsWithoutTrapping() {
        #expect(Retry.nanoseconds(0.25) == 250_000_000)
        #expect(Retry.nanoseconds(1) == 1_000_000_000)
        #expect(Retry.nanoseconds(0) == 0)
        #expect(Retry.nanoseconds(-1) == 0)
        #expect(Retry.nanoseconds(.nan) == 0)
        #expect(Retry.nanoseconds(.infinity) == 0)
        #expect(Retry.nanoseconds(-.infinity) == 0)
        #expect(Retry.nanoseconds(18_446_744_074) == .max)
        #expect(Retry.nanoseconds(1e300) == .max)
        #expect(Retry.nanoseconds(18_446_744_073) > 18_446_744_072_000_000_000)
        #expect(Retry.nanoseconds(18_446_744_073) < .max)
    }

    @Test func aConnectionFailureIsRetried() async throws {
        let http = MockHTTPClient()
        http.enqueue(.failure(URLError(.networkConnectionLost)))
        http.enqueue(.json(["ok": true]))
        let transport = try transport(http)
        _ = try await transport.request(method: "GET", path: "/api/v1/ctx/traces")
        #expect(http.callCount == 2)
    }
}
