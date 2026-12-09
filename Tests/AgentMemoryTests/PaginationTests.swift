import Foundation
import Testing
@testable import AgentMemory

@Suite struct PaginationTests {
    private func client(_ http: MockHTTPClient) throws -> AgentMemory {
        let transport = try AgentMemoryTransport(endpoint: "https://api.memory.test", apiKey: "k", client: http, sleeper: { _ in })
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
}
