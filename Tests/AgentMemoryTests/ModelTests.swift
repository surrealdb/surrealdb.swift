import Foundation
import Testing
@testable import AgentMemory

@Suite struct ModelTests {
    private func client(_ http: MockHTTPClient) throws -> AgentMemory {
        let transport = try AgentMemoryTransport(endpoint: "https://api.memory.test", apiKey: "k", client: http, sleeper: { _ in })
        return AgentMemory(context: "ctx", transport: transport)
    }

    @Test func enumsHoldTheValuesTheAPIDefines() {
        #expect(Tier.allCases.map(\.rawValue) == ["direct", "cache", "hybrid", "escalated"])
        let kinds: [String] = ["attribute", "entity", "action", "chunk", "memory_chunk", "turn", "section"]
        #expect(ResultKind.allCases.map(\.rawValue) == kinds)
    }

    @Test func recallDecodesAnEscalatedTierAndTurnAndActionHits() async throws {
        let http = MockHTTPClient()
        let turnHit: [String: Any] = ["id": "turn:1", "source": "turn", "score": 0.9, "text": "I moved to Lisbon"]
        let actionHit: [String: Any] = ["id": "action:1", "source": "action", "score": 0.5, "text": "moved"]
        let trace: [String: Any] = [
            "traceId": "t", "resolutionTier": "escalated", "tierReason": "r",
            "latencyMs": 5, "retrievedCount": 2, "topScores": [0.9, 0.5]
        ]
        http.enqueue(.json([
            "hits": [turnHit, actionHit], "tier": "escalated", "classificationKind": "hybrid",
            "seedEntities": [String](), "queryMs": 5, "trace": trace
        ]))
        let result = try await client(http).recall("where do I live?")
        #expect(result.tier == .escalated)
        #expect(result.hits.map(\.source) == [.turn, .action])
    }

    @Test func traceStatsDecodeTheirTierCounts() async throws {
        let http = MockHTTPClient()
        let tierCounts: [String: Any] = ["direct": 1, "escalated": 2, "hybrid": 3]
        let retrieval: [String: Any] = ["traces": 1, "avgCandidateSet": 1.0, "maxCandidateSet": 1]
        let contradiction: [String: Any] = ["contradictions": 0, "reconciliations": 0, "contradictionRate": 0.0]
        let supersession: [String: Any] = ["supersessionEvents": 0, "entitiesChurned": 0, "churnPerEntity": 0.0]
        let sourceKinds: [[String: Any]] = [["kind": "turn", "count": 1]]
        http.enqueue(.json([
            "totalQueries": 6, "cacheHits": 0, "cacheHitRate": 0.0, "avgLatencyMs": 1.0, "windowHours": 24,
            "responseTracesTotal": 6, "responseTracesCached": 0, "tierCounts": tierCounts,
            "sourceKindDistribution": sourceKinds, "retrieval": retrieval,
            "contradiction": contradiction, "supersession": supersession
        ]))
        let stats = try await client(http).traces.stats()
        #expect(stats.tierCounts == TierCounts(direct: 1, escalated: 2, hybrid: 3))
    }
}
