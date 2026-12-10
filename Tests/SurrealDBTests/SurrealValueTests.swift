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
func surrealPredicate_buildsExpectedSQL() {
    struct Model: SurrealModel {
        static let surrealTable = "person"
    }

    let predicate = (SurrealField<Model, Int>("age") >= 21) && (SurrealField<Model, String>("name") == "Alice")

    // Values are bound, never spliced into the statement text.
    #expect(predicate.raw.range(of: #"^\(`age` >= \$_pv\d+ AND `name` = \$_pv\d+\)$"#, options: .regularExpression) != nil)
    #expect(Set(predicate.bindings.values) == [.int(21), .string("Alice")])
}
