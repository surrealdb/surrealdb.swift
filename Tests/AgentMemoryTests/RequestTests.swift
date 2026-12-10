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

    /// Reads a query as a form-decoding server does: `+` is a space, then percent-decoding.
    private func formDecoded(_ query: String) -> [String: String] {
        var values: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            values[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        return values
    }

    @Test func queryValuesReachTheServerUnchanged() async throws {
        let http = MockHTTPClient()
        let memory = try client(http, maxRetries: 0)
        // The mock answers nothing, so each call fails once its request is recorded.
        _ = try? await memory.memory.audit(kind: "a&b=c", since: "2026-01-01T00:00:00+02:00", until: "50% off #1")
        _ = try? await memory.documents.keywords.list(q: "c++ & go")
        let queries = http.recorded.map { $0.url.query ?? "" }
        #expect(queries.count == 2)
        #expect(queries.allSatisfy { !$0.contains("+") })
        let expected: [[String: String]] = [
            ["kind": "a&b=c", "since": "2026-01-01T00:00:00+02:00", "until": "50% off #1"],
            ["q": "c++ & go"]
        ]
        #expect(queries.map(formDecoded) == expected)
    }

    @Test func documentListsNameTheirFiltersAsTheAPIDoes() async throws {
        let http = MockHTTPClient()
        let memory = try client(http, maxRetries: 0)
        // The mock answers nothing, so each call fails once its request is recorded.
        _ = try? await memory.documents.list(status: .ready, mimeType: "application/pdf", page: 2, pageSize: 10)
        _ = try? await memory.documents.chunks("document:d1", page: 2, pageSize: 10)
        _ = try? await memory.documents.keywords.list(page: 2, pageSize: 10)
        let expected: [[String: String]] = [
            ["status": "ready", "mimeType": "application/pdf", "page": "2", "pageSize": "10"],
            ["page": "2", "pageSize": "10"],
            ["page": "2", "pageSize": "10"]
        ]
        #expect(http.recorded.map { formDecoded($0.url.query ?? "") } == expected)
    }
}
