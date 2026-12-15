import Foundation
import Testing
@testable import SurrealDB

private struct Tombstone: Codable, Equatable {
    var name: String?
    var deleted: Int??
}

@Test
func coding_aDoubleOptionalKeepsNullApartFromNone() throws {
    #expect(try SurrealValue.object(["deleted": .null]).decode(Tombstone.self) == Tombstone(name: nil, deleted: .some(nil)))
    #expect(try SurrealValue.object(["deleted": .none]).decode(Tombstone.self) == Tombstone(name: nil, deleted: nil))
    #expect(try SurrealValue.object([:]).decode(Tombstone.self) == Tombstone(name: nil, deleted: nil))
    #expect(try SurrealValue.object(["deleted": .int(1), "name": .null]).decode(Tombstone.self) == Tombstone(name: nil, deleted: 1))

    #expect(try SurrealValue.fromEncodable(Tombstone(name: nil, deleted: .some(nil))) == .object(["deleted": .null]))
    #expect(try SurrealValue.fromEncodable(Tombstone(name: nil, deleted: nil)) == .object([:]))
}

@SurrealModel("tombstone")
private struct StoredTombstone: Codable, Sendable {
    var id: SurrealRecordID?
    var name: String
    var deleted: Date??
}

@Test
func integration_aNullFieldSurvivesAReadModifyWrite() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }
        _ = try await client.queryRaw("""
            DEFINE TABLE tombstone SCHEMAFULL;
            DEFINE FIELD name ON tombstone TYPE string;
            DEFINE FIELD deleted ON tombstone TYPE datetime | null;
            CREATE tombstone:1 SET name = 'a', deleted = NULL;
            """)
        let id = SurrealRecordID(table: "tombstone", id: .int(1))
        guard var row = try await client.select(recordID: id, as: StoredTombstone.self) else {
            Issue.record("\(endpoint): expected the record")
            continue
        }
        #expect(row.deleted == .some(nil), "\(endpoint)")
        row.name = "b"
        _ = try await client.update(recordID: id, content: row)
        let stored = try await client.queryRaw("RETURN (SELECT VALUE deleted FROM ONLY tombstone:1);").first?.result
        #expect(stored == .null, "\(endpoint)")
    }
}
