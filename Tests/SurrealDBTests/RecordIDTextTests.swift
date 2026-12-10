import Foundation
import PotentCBOR
import Testing
@testable import SurrealDB

private struct Escaped: SurrealModel, Codable, Sendable {
    static let surrealTable = "escaped"
    var id: SurrealRecordID?
    var n: Int
}

@Test
func recordID_decodesTheServersEscapes() throws {
    // The server writes \0 \r \t \n \b \f \\ and the delimiter as escapes.
    let keys: [(String, String)] = [
        ("t:`a\\nb`", "a\nb"),
        ("t:`a\\tb\\rc`", "a\tb\rc"),
        ("t:`\\0\\b\\f`", "\0\u{08}\u{0C}"),
        ("t:`a\\\\b\\`c`", "a\\b`c"),
        ("t:⟨a\\⟩b⟩", "a⟩b"),
        ("t:`a\\u{41}b`", "aAb"),
    ]
    for (text, key) in keys {
        #expect(SurrealRecordID(parsing: text) == SurrealRecordID(table: "t", id: .string(key)), "\(text)")
    }
    #expect(SurrealRecordID(parsing: "`t\\nx`:1") == SurrealRecordID(table: "t\nx", id: .int(1)))
    #expect(SurrealRecordID(parsing: "t:['a\\nb']") == SurrealRecordID(table: "t", id: .array([.string("a\nb")])))
    #expect(SurrealRecordID(parsing: "t:`a\\qb`") == nil)
    // Tag 8 as text reads the same way.
    let tagged = CBOR.tagged(CBORSurrealCodec.tagRecordID, .utf8String("t:`a\\nb`"))
    #expect(try CBORSurrealCodec.fromCBOR(tagged) == .recordID(SurrealRecordID(table: "t", id: .string("a\nb"))))
}

@Test
func integration_recordIDsWithEscapedKeysRoundTripOverJSON() async throws {
    guard IntegrationEnv.enabled else { return }

    let client = try SurrealClient(endpoint: httpEndpoint(), wireProtocol: .json)
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: "t_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))

    let keys = ["a\nb", "a\tb", "a\rb", "a\u{08}\u{0C}b", "a\\b", "a`b", "a⟩b"]
    for key in keys {
        _ = try await client.queryRaw("CREATE type::record('escaped', $k) SET n = 1;", bindings: ["k": .string(key)])
    }
    // Each id the server sends back names its record: writing through it
    // updates that record rather than creating another.
    let read = try await client.select(Escaped.self)
    #expect(Set(read.compactMap(\.id)) == Set(keys.map { SurrealRecordID(table: "escaped", id: .string($0)) }))
    for record in read {
        _ = try await client.upsert(recordID: try #require(record.id), content: Escaped(id: nil, n: 2))
    }
    let after = try await client.queryRaw("SELECT VALUE n FROM escaped;")
    #expect(after.first?.result == .array(Array(repeating: .int(2), count: keys.count)))
}
