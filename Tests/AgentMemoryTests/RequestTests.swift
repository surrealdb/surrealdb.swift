import Foundation
import Testing
@testable import AgentMemory

@Suite struct RequestTests {
    private func client(_ http: MockHTTPClient, maxRetries: Int = AgentMemoryTransport.defaultMaxRetries) throws -> AgentMemory {
        let transport = try AgentMemoryTransport(
            endpoint: "https://api.memory.test",
            apiKey: "k",
            maxRetries: maxRetries,
            client: http,
            sleeper: { _ in }
        )
        return AgentMemory(context: "ctx", transport: transport)
    }

    private func bucket() -> Int {
        Int(Date().timeIntervalSince1970) / Idempotency.defaultBucketSeconds
    }

    @Test func identicalWritesCarryTheSameIdempotencyKey() async throws {
        let http = MockHTTPClient()
        for _ in 0..<20 {
            http.enqueue(.json(["sessionId": "session:s1", "mode": "full"]))
        }
        let memory = try client(http)
        let triple = Triple(entity: TripleEntity(type: "person", name: "tobie"), key: "city", value: "Lisbon", memoryCategory: .identity)
        let start = bucket()
        for _ in 0..<20 {
            _ = try await memory.remember(
                "I moved to Lisbon",
                triples: [triple],
                infer: .full,
                sessionId: "session:s1",
                scope: ["team/eng", ["org/acme", "tier/gold"]],
                role: .user,
                memoryCategory: .identity,
                labels: ["src=app"]
            )
        }
        let end = bucket()
        let bodies = Set(http.recorded.map { $0.body ?? Data() })
        let keys = Set(http.recorded.map { $0.headers["Idempotency-Key"] ?? "" })
        #expect(bodies.count == 1)
        // The key also covers a 30 s time bucket, so it may change if the calls straddle a bucket's end.
        if start == end {
            #expect(keys.count == 1)
        }
        #expect(!keys.contains(""))
    }
}
