import Foundation
import Testing
@testable import SurrealDB

@Test
func surrealValue_JSONRoundTrip() throws {
    let original: SurrealValue = .object([
        "id": .string("user:1"),
        "age": .int(42),
        "tags": .array([.string("swift"), .string("cbor")]),
    ])

    let object = try original.jsonObject()
    let roundTrip = try SurrealValue(jsonObject: object)

    #expect(roundTrip == original)
}

@Test
func surrealValue_jsonObjectKeepsZeroAndOneAsNumbers() throws {
    let parsed = try JSONSerialization.jsonObject(with: Data("[0, 1, 2, 1.0, 1.5, true, false, -1]".utf8))
    let expected: [SurrealValue] = [.int(0), .int(1), .int(2), .double(1), .double(1.5), .bool(true), .bool(false), .int(-1)]
    #expect(try SurrealValue(jsonObject: parsed) == .array(expected))

    let native: [String: Any] = ["count": 1, "ratio": 0.0, "flag": true, "big": UInt64.max]
    let object: [String: SurrealValue] = ["count": .int(1), "ratio": .double(0), "flag": .bool(true), "big": .double(Double(UInt64.max))]
    #expect(try SurrealValue(jsonObject: native) == .object(object))
}

@Test
func surrealValue_jsonCarriesGeometriesAsGeoJSONAndRangesAsText() throws {
    func json(_ value: SurrealValue) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed) }
    let point = try #require(try json(.geometry(.point([1.5, 2]))) as? [String: Any])
    #expect(point["type"] as? String == "Point")
    #expect(point["coordinates"] as? [Double] == [1.5, 2])
    let collection = try #require(try json(.geometry(.collection([.line([[0, 1], [2, 3]])]))) as? [String: Any])
    let line = try #require((collection["geometries"] as? [[String: Any]])?.first)
    #expect(collection["type"] as? String == "GeometryCollection")
    #expect(line["type"] as? String == "LineString")
    #expect(line["coordinates"] as? [[Double]] == [[0, 1], [2, 3]])
    #expect((try SurrealValue.geometry(.point([1.5, 2])).jsonObject() as? [String: Any])?["type"] as? String == "Point")
    #expect(try json(.range(SurrealRange(begin: .included(.int(1)), end: .excluded(.int(5))))) as? String == "1..5")
}

@Test
func integration_jsonWireSendsGeometriesAsGeoJSON() async throws {
    guard IntegrationEnv.enabled else { return }

    // A variable goes as a bound value, not a literal in the query: JSON
    // carries a geometry as a GeoJSON object and a range as its text.
    let client = try SurrealClient(endpoint: wsEndpoint(), wireProtocol: .json)
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    try await client.set("g", value: .geometry(.polygon([[[0, 0], [1, 0], [1, 1], [0, 0]]])))
    try await client.set("r", value: .range(SurrealRange(begin: .included(.int(1)), end: .excluded(.int(5)))))
    let rows = try await client.queryRaw("RETURN [$g.type, array::len($g.coordinates[0]), $r];")
    #expect(rows.first?.result == .array([.string("Polygon"), .int(4), .string("1..5")]))
}

@Test
func surrealPredicate_buildsExpectedSQL() {
    struct Model: SurrealModel {
        static let surrealTable = "person"
    }

    let predicate = (SurrealField<Model, Int>("age") >= 21) && (SurrealField<Model, String>("name") == "Alice")

    // Values are bound, never spliced into the statement text.
    #expect(predicate.raw.range(of: #"^\(`age` >= \$_pv\d+ AND `name` = \$_pv\d+\)$"#, options: .regularExpression) != nil)
    #expect(Set(predicate.bindings.values) == [.int(21), .string("Alice")])
}
