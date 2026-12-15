import Foundation
import Testing
@testable import SurrealDB

/// Unix seconds and the server's text for them, in the proleptic Gregorian
/// calendar (the instants from Python's `datetime`).
private let datetimes: [(TimeInterval, String)] = [
    (1_704_164_645, "2024-01-02T03:04:05Z"),
    (1_704_164_645.5, "2024-01-02T03:04:05.500Z"),
    (1_704_164_645.123456, "2024-01-02T03:04:05.123456Z"),
    (-0.5, "1969-12-31T23:59:59.500Z"),
    (-14_826_672_000, "1500-03-01T00:00:00Z"),
    (-62_198_755_200, "-0001-01-01T00:00:00Z"),
    (253_402_300_800, "+10000-01-01T00:00:00Z"),
]

@Test
func datetime_textIsProlepticGregorianToTheMicrosecond() {
    for (seconds, text) in datetimes {
        #expect(SurrealValue.iso8601Fractional(Date(timeIntervalSince1970: seconds)) == text)
        let parsed = SurrealValue.parseISO8601(text)?.timeIntervalSince1970 ?? .nan
        #expect(abs(parsed - seconds) < 1e-6, "\(text)")
    }
    let nanos = SurrealValue.parseISO8601("2024-01-02T03:04:05.123456789Z")?.timeIntervalSince1970 ?? .nan
    #expect(abs(nanos - 1_704_164_645.123456789) < 1e-6)
    #expect(SurrealValue.parseISO8601("2024-01-02t04:34:05+01:30") == Date(timeIntervalSince1970: 1_704_164_645))
    for text in ["2024-02-30T00:00:00Z", "2024-13-01T00:00:00Z", "2024-01-02", "2024-01-02T03:04:05", "2024-01-02T03:04:05.Z", "2024-01-02T03:04:05Zx"] {
        #expect(SurrealValue.parseISO8601(text) == nil, "\(text)")
    }
}

@Test
func integration_datetimeTextMeansTheSameInstantToTheServer() async throws {
    guard IntegrationEnv.enabled else { return }

    // JSON carries datetimes as text: the server's, read back, and the
    // client's, written into the query as d"..." literals.
    let client = try SurrealClient(endpoint: httpEndpoint(), wireProtocol: .json)
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)

    for (seconds, text) in datetimes {
        let date = Date(timeIntervalSince1970: seconds)
        let rows = try await client.queryRaw("RETURN [<string> $at[0], d\"\(text)\"];", bindings: ["at": .array([.datetime(date)])])
        guard case .array(let pair)? = rows.first?.result, pair.count == 2 else {
            Issue.record("\(text): \(rows.map(\.result))")
            continue
        }
        #expect(pair[0] == .string(text), "\(text)")
        let read = try pair[1].decode(Date.self).timeIntervalSince1970
        #expect(abs(read - seconds) < 1e-6, "\(text)")
    }
}
