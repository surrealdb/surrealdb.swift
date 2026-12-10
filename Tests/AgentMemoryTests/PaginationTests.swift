import Foundation
import Testing
@testable import AgentMemory

@Suite struct PaginationTests {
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

    /// The page block the API returns beside the rows: more to come, and the total asked for with `count`.
    private func pageJSON() -> [String: Any] {
        ["hasMore": true, "nextCursor": "c1", "totalSize": 2]
    }

    private let expectedPage = PageMeta(hasMore: true, nextCursor: "c1", totalSize: 2)

    @Test func governanceListsDecodeTheirPage() async throws {
        let http = MockHTTPClient()
        let scope: [String: Any] = ["path": "org/acme/", "createdAt": "t"]
        let principal: [String: Any] = ["id": "alpha-bot", "kind": "agent", "displayName": "Alpha", "grants": ["org/*": ["read"]]]
        let key: [String: Any] = ["id": "abc", "name": "ci", "createdAt": "t"]
        http.enqueueMany([
            .json(["scopes": [scope], "page": pageJSON()]),
            .json(["principals": [principal], "page": pageJSON()]),
            .json(["keys": [key], "page": pageJSON()])
        ])
        let memory = try client(http)

        let scopes = try await memory.scopes.list()
        #expect(scopes.scopes.map(\.path) == ["org/acme/"])
        #expect(scopes.page == expectedPage)

        let principals = try await memory.principals.list()
        #expect(principals.principals.map(\.id) == ["alpha-bot"])
        #expect(principals.page == expectedPage)

        let keys = try await memory.keys.list()
        #expect(keys.keys.map(\.name) == ["ci"])
        #expect(keys.page == expectedPage)
    }

    @Test func documentListsDecodeTheirPage() async throws {
        let http = MockHTTPClient()
        let document: [String: Any] = [
            "id": "document:d1", "title": "T", "source": "s", "mimeType": "text/plain", "status": "ready",
            "contentHash": "h", "sizeBytes": 3, "version": 1, "createdAt": "t", "updatedAt": "t"
        ]
        let chunk: [String: Any] = ["id": "chunk:1", "document": "document:d1", "position": 0, "charStart": 0, "charEnd": 3, "text": "abc"]
        let keyword: [String: Any] = ["id": "keyword:1", "normalised": "abc", "text": "abc", "documentCount": 1]
        http.enqueueMany([
            .json(["documents": [document], "page": pageJSON()]),
            .json(["chunks": [chunk], "page": pageJSON()]),
            .json(["keywords": [keyword], "page": pageJSON()])
        ])
        let memory = try client(http)

        let documents = try await memory.documents.list()
        #expect(documents.documents.map(\.id) == ["document:d1"])
        #expect(documents.page == expectedPage)

        let chunks = try await memory.documents.chunks("document:d1")
        #expect(chunks.chunks.map(\.id) == ["chunk:1"])
        #expect(chunks.page == expectedPage)

        let keywords = try await memory.documents.keywords.list()
        #expect(keywords.keywords.map(\.id) == ["keyword:1"])
        #expect(keywords.page == expectedPage)
    }

    /// One row of each list, in the shape the API returns it.
    private enum Row {
        static func scope() -> [String: Any] { ["path": "org/acme/", "createdAt": "t"] }
        static func principal() -> [String: Any] { ["id": "alpha-bot", "kind": "agent", "displayName": "Alpha", "grants": [String: Any]()] }
        static func key() -> [String: Any] { ["id": "abc", "name": "ci", "createdAt": "t"] }
        static func document() -> [String: Any] {
            [
                "id": "document:d1", "title": "T", "source": "s", "mimeType": "text/plain", "status": "ready",
                "contentHash": "h", "sizeBytes": 3, "version": 1, "createdAt": "t", "updatedAt": "t"
            ]
        }
        static func chunk() -> [String: Any] { ["id": "chunk:1", "document": "document:d1", "position": 0, "charStart": 0, "charEnd": 3, "text": "abc"] }
        static func keyword() -> [String: Any] { ["id": "keyword:1", "normalised": "abc", "text": "abc", "documentCount": 1] }
        static func entity() -> [String: Any] {
            ["id": "entity:1", "entityType": "person", "name": "tobie", "memoryCategory": "identity", "importance": 0.5, "createdAt": "t", "updatedAt": "t"]
        }
        static func trace() -> [String: Any] {
            ["id": "trace:1", "queryText": "q", "resolutionTier": "direct", "tierReason": "r", "latencyMs": 1, "cached": false, "createdAt": "t"]
        }
        static func turn() -> [String: Any] { ["id": "turn:1", "session": "session:s1", "seq": 1, "role": "user", "content": "hi", "createdAt": "t"] }
        static func audit() -> [String: Any] {
            ["traceId": "trace:1", "kind": "decision", "cost": 0.0, "latencyMs": 1, "rowsTouched": 1, "createdAt": "t"]
        }
    }

    private typealias Walk = (collection: String, row: [String: Any], all: (AgentMemory) async throws -> Int)

    private func walks() -> [Walk] {
        let session: (AgentMemory) -> AgentMemorySession = {
            AgentMemorySession(transport: $0.transport, contextId: "ctx", info: SessionInfo(id: "session:s1"))
        }
        return [
            ("scopes", Row.scope(), { try await $0.scopes.listAll(limit: 1).count }),
            ("principals", Row.principal(), { try await $0.principals.listAll(limit: 1).count }),
            ("keys", Row.key(), { try await $0.keys.listAll(limit: 1).count }),
            ("documents", Row.document(), { try await $0.documents.listAll(limit: 1).count }),
            ("chunks", Row.chunk(), { try await $0.documents.allChunks("document:d1", limit: 1).count }),
            ("keywords", Row.keyword(), { try await $0.documents.keywords.listAll(limit: 1).count }),
            ("entities", Row.entity(), { try await $0.entities.listAll(limit: 1).count }),
            ("traces", Row.trace(), { try await $0.traces.listAll(limit: 1).count }),
            ("turns", Row.turn(), { try await session($0).allTurns(limit: 1).count }),
            ("rows", Row.audit(), { try await $0.auditAll(limit: 1).count })
        ]
    }

    @Test func walkingAListFollowsTheCursorToTheLastPage() async throws {
        for walk in walks() {
            let http = MockHTTPClient()
            let first: [String: Any] = [walk.collection: [walk.row], "page": ["hasMore": true, "nextCursor": "c1"]]
            let last: [String: Any] = [walk.collection: [walk.row, walk.row], "page": ["hasMore": false]]
            http.enqueueMany([.json(first), .json(last)])
            #expect(try await walk.all(client(http)) == 3, "\(walk.collection)")
            let queries = http.recorded.map { $0.url.query ?? "" }
            #expect(queries == ["limit=1", "limit=1&cursor=c1"], "\(walk.collection)")
        }
    }

    @Test func walkingAListThrowsOnARepeatedCursor() async throws {
        for walk in walks() {
            let http = MockHTTPClient()
            let page: [String: Any] = [walk.collection: [walk.row], "page": ["hasMore": true, "nextCursor": "c1"]]
            http.enqueueMany([.json(page), .json(page), .json(page)])
            do {
                _ = try await walk.all(client(http))
                Issue.record("\(walk.collection): the walk ended")
            } catch let error as AgentMemoryError {
                #expect(error.title == "Repeated pagination cursor", "\(walk.collection)")
                #expect(error.detail?.contains("`\(walk.collection)`") == true, "\(walk.collection)")
            }
            #expect(http.callCount == 2, "\(walk.collection)")
        }
    }

    @Test func listsSendTheirPageOptions() async throws {
        let http = MockHTTPClient()
        let memory = try client(http, maxRetries: 0)
        let session = AgentMemorySession(transport: memory.transport, contextId: "ctx", info: SessionInfo(id: "session:s1"))
        // The mock answers nothing, so each call fails once its request is recorded.
        _ = try? await memory.scopes.list(limit: 5, cursor: "c0")
        _ = try? await memory.principals.list(limit: 5, cursor: "c0", count: true)
        _ = try? await memory.keys.list(limit: 5, cursor: "c0", count: true)
        _ = try? await memory.documents.list(limit: 5, cursor: "c0", count: true)
        _ = try? await memory.documents.chunks("document:d1", limit: 5, cursor: "c0", count: true)
        _ = try? await memory.documents.keywords.list(limit: 5, cursor: "c0", count: true)
        _ = try? await memory.entities.list(type: "person", limit: 5, cursor: "c0", count: true)
        _ = try? await memory.traces.list(limit: 5, cursor: "c0", count: true)
        _ = try? await session.turns(limit: 5, cursor: "c0", count: true)
        _ = try? await memory.memory.audit(kind: "decision", limit: 5, cursor: "c0")
        let expected: [String] = [
            "/scopes?limit=5&cursor=c0",
            "/principals?limit=5&cursor=c0&count=true",
            "/keys?limit=5&cursor=c0&count=true",
            "/documents?limit=5&cursor=c0&count=true",
            "/documents/document%3Ad1/chunks?limit=5&cursor=c0&count=true",
            "/documents/keywords?limit=5&cursor=c0&count=true",
            "/entities?type=person&limit=5&cursor=c0&count=true",
            "/traces?limit=5&cursor=c0&count=true",
            "/sessions/session%3As1/turns?limit=5&cursor=c0&count=true",
            "/audit?kind=decision&limit=5&cursor=c0"
        ]
        let sent = http.recorded.map { $0.url.absoluteString.replacingOccurrences(of: "https://api.memory.test/api/v1/ctx", with: "") }
        #expect(sent == expected)
    }
}
