import Foundation
import Testing
@testable import SurrealDB

private struct Item: SurrealModel, Codable, Sendable, Equatable {
    static let surrealTable = "item"
    var id: SurrealRecordID?
    var name: String
    var qty: Int

    init(id: SurrealRecordID? = nil, name: String, qty: Int) {
        self.id = id
        self.name = name
        self.qty = qty
    }

    enum Fields {
        static let name = SurrealField<Item, String>("name")
    }
}

/// A partial update: only the fields to change.
private struct ItemChanges: Encodable, Sendable {
    var name: String?
    var qty: Int?
}

private struct Link: SurrealModel, Codable, Sendable {
    static let surrealTable = "link"
    var id: SurrealRecordID?
    var from: SurrealRecordID
    var to: SurrealRecordID
    var weight: Int

    enum CodingKeys: String, CodingKey {
        case id, weight
        case from = "in"
        case to = "out"
    }
}

private func item(_ n: Int64) -> SurrealRecordID {
    SurrealRecordID(table: "item", id: .int(n))
}

@Test
func ranges_fromSwiftRanges() {
    #expect(SurrealRange(1...3) == SurrealRange(begin: .included(.int(1)), end: .included(.int(3))))
    #expect(SurrealRange(1..<3) == SurrealRange(begin: .included(.int(1)), end: .excluded(.int(3))))
    #expect(SurrealRange(2...) == SurrealRange(begin: .included(.int(2)), end: .unbounded))
    #expect(SurrealRange(..<5) == SurrealRange(begin: .unbounded, end: .excluded(.int(5))))
    #expect(SurrealRecordRange(table: "t", range: SurrealRange(1...2)).surrealValue
        == .recordID(SurrealRecordID(table: "t", id: .range(SurrealRange(1...2)))))
}

@Test
func patchOperations_encodeAsJSONPatch() {
    #expect(SurrealPatchOperation.replace(path: "/a", value: .int(1)).surrealValue
        == .object(["op": .string("replace"), "path": .string("/a"), "value": .int(1)]))
    #expect(SurrealPatchOperation.move(from: "/a", path: "/b").surrealValue
        == .object(["op": .string("move"), "from": .string("/a"), "path": .string("/b")]))
}

@Test
func integration_insertMergePatchRelateAndRanges() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }

        // insert: many in one statement, then one.
        let inserted = try await client.insert((1...4).map { Item(id: item(Int64($0)), name: "i\($0)", qty: $0) })
        #expect(inserted.count == 4)
        let fifth = try await client.insert(Item(id: item(5), name: "i5", qty: 5))
        #expect(fifth?.id == item(5))

        // merge: only the given fields change.
        let merged = try await client.merge(recordID: item(1), with: ["qty": SurrealValue.int(10)], as: Item.self)
        #expect(merged == Item(id: item(1), name: "i1", qty: 10))
        // A nil optional is left out and keeps the field; .null clears it.
        let partial = try await client.merge(recordID: item(1), with: ItemChanges(name: nil, qty: 11), as: Item.self)
        #expect(partial == Item(id: item(1), name: "i1", qty: 11))
        let cleared = try await client.merge(recordID: item(1), with: ["name": SurrealValue.null], as: SurrealValue.self)
        if case .object(let fields)? = cleared {
            #expect(fields["name"] == .null)
        } else {
            Issue.record("Expected the merged record, got \(String(describing: cleared))")
        }
        _ = try await client.merge(recordID: item(1), with: ["name": "i1"], as: Item.self)
        let byPredicate = try await client.merge(Item.self, with: ["qty": SurrealValue.int(0)], where: Item.Fields.name == "i2")
        #expect(byPredicate.map(\.qty) == [0])
        #expect(try await client.select(recordID: item(3), as: Item.self)?.qty == 3)

        // patch: applied as a whole, or not at all.
        let patched = try await client.patch(recordID: item(3), [.replace(path: "/qty", value: .int(33))], as: Item.self)
        #expect(patched?.qty == 33)
        await #expect(throws: SurrealError.self) {
            _ = try await client.patch(recordID: item(3), [
                .replace(path: "/qty", value: .int(99)),
                .test(path: "/name", value: .string("wrong")),
            ], as: Item.self)
        }
        #expect(try await client.select(recordID: item(3), as: Item.self)?.qty == 33)

        // Record ranges.
        let range = SurrealRecordRange(table: "item", range: SurrealRange(2...4))
        #expect(try await client.select(range: range, as: Item.self).map(\.id) == [item(2), item(3), item(4)])
        let bumped = try await client.merge(range: SurrealRecordRange(table: "item", range: SurrealRange(4...)), with: ["flag": true], as: SurrealValue.self)
        #expect(bumped.count == 2)
        let deleted = try await client.delete(range: SurrealRecordRange(table: "item", range: SurrealRange(..<2)), as: Item.self)
        #expect(deleted.map(\.id) == [item(1)])
        #expect(try await client.select(Item.self).count == 4)

        // relate: one edge, then a fan-out.
        let edge = try await client.relate(item(2), "link", item(3), content: .object(["weight": .int(7)]), as: Link.self)
        #expect(edge?.from == item(2))
        #expect(edge?.to == item(3))
        #expect(edge?.weight == 7)
        let fan = try await client.relate([item(2)], "link", [item(4), item(5)], content: .object(["weight": .int(1)]), as: Link.self)
        #expect(Set(fan.map(\.to)) == [item(4), item(5)])

        // insertRelation: edges from values.
        let more = try await client.insertRelation([
            Link(id: nil, from: item(3), to: item(4), weight: 2),
            Link(id: nil, from: item(4), to: item(5), weight: 3),
        ])
        #expect(more.map(\.weight).sorted() == [2, 3])
        let outgoing = try await client.queryRaw("SELECT VALUE ->link->item FROM ONLY $i;", bindings: ["i": .recordID(item(2))]).first?.result
        if case .array(let targets)? = outgoing {
            #expect(targets.count == 3)
        } else {
            Issue.record("Expected an array of linked records, got \(String(describing: outgoing))")
        }
    }
}

@Test
func integration_mergePatchRelateTargetRecordsOverJSON() async throws {
    guard IntegrationEnv.enabled else { return }

    // JSON sends record ids and tables as strings; the statements must still
    // address the records rather than a string.
    let client = try SurrealClient(endpoint: httpEndpoint(), wireProtocol: .json)
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: "t_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))
    _ = try await client.queryRaw("CREATE item:1 SET name = 'a', qty = 1; CREATE item:2 SET name = 'b', qty = 2; CREATE item:3 SET name = 'c', qty = 3;")

    _ = try await client.merge(recordID: item(1), with: ["qty": SurrealValue.int(10)], as: SurrealValue.self)
    _ = try await client.patch(recordID: item(2), [.replace(path: "/qty", value: .int(20))], as: SurrealValue.self)
    _ = try await client.relate(item(1), "link", item(2), content: .object(["weight": .int(1)]), as: SurrealValue.self)
    _ = try await client.relate([item(1)], "link", [item(2), item(3)], content: .object(["weight": .int(2)]), as: SurrealValue.self)
    // A predicate binding named like the SDK's own keeps its value.
    let none = try await client.merge(Item.self, with: ["qty": SurrealValue.int(0)], where: SurrealPredicate(raw: "$_sdk_data", bindings: ["_sdk_data": .bool(false)]))
    #expect(none.isEmpty)
    // Even when it also binds the name the SDK would rename it to.
    let probe = try #require((SurrealField<Item, Int>("qty") == 1).bindings.keys.first)
    let next = "_pv\(UInt64(probe.dropFirst(3))! + 1)"
    let stillNone = try await client.merge(Item.self, with: ["qty": SurrealValue.int(0)], where: SurrealPredicate(
        raw: "$_sdk_data OR !$\(next)",
        bindings: ["_sdk_data": .bool(false), next: .bool(true)]
    ))
    #expect(stillNone.isEmpty)

    let qty = try await client.queryRaw("SELECT VALUE qty FROM item ORDER BY id;").first?.result
    #expect(qty == .array([.int(10), .int(20), .int(3)]))
    let links = try await client.queryRaw("RETURN count(SELECT * FROM link);").first?.result
    #expect(links == .int(3))

    // Record ranges, and edges inserted from values.
    let range = SurrealRecordRange(table: "item", range: SurrealRange(2...3))
    #expect(try await client.select(range: range, as: SurrealValue.self).count == 2)
    #expect(try await client.merge(range: range, with: ["flag": true], as: SurrealValue.self).count == 2)
    _ = try await client.insertRelation([Link(id: nil, from: item(3), to: item(1), weight: 5)])
    #expect(try await client.queryRaw("RETURN count(SELECT * FROM link WHERE weight = 5);").first?.result == .int(1))
    #expect(try await client.delete(range: SurrealRecordRange(table: "item", range: SurrealRange(3...)), as: SurrealValue.self).count == 1)
}

@Test
func recordRange_rendersAsSurrealQL() {
    #expect(SurrealRecordRange(table: "item", range: SurrealRange(2...4)).surrealValue.sqlLiteral == "item:2..=4")
    #expect(SurrealRecordRange(table: "sr", begin: .excluded(.string("a")), end: .unbounded).surrealValue.sqlLiteral == "sr:`a`>..")
    #expect(SurrealRecordRange(table: "sr", begin: .unbounded, end: .excluded(.string("b"))).surrealValue.sqlLiteral == "sr:..`b`")
}

@Test
func recordIDMethods_refuseARangeKeyBeforeSending() async throws {
    // Not connected: a call that got as far as sending would throw notConnected.
    let client = try SurrealClient(endpoint: "http://127.0.0.1:1")
    let range = SurrealRecordID(table: "item", id: .range(SurrealRange(1...2)))
    let item = Item(name: "x", qty: 1)
    let calls: [(String, () async throws -> Void)] = [
        ("select", { _ = try await client.select(recordID: range, as: Item.self) }),
        ("create", { _ = try await client.create(recordID: range, content: item) }),
        ("update", { _ = try await client.update(recordID: range, content: item) }),
        ("upsert", { _ = try await client.upsert(recordID: range, content: item) }),
        ("merge", { _ = try await client.merge(recordID: range, with: ItemChanges(qty: 2), as: Item.self) }),
        ("patch", { _ = try await client.patch(recordID: range, [.remove(path: "/qty")], as: Item.self) }),
        ("delete", { _ = try await client.delete(recordID: range, as: Item.self) }),
    ]
    for (name, call) in calls {
        do {
            try await call()
            Issue.record("\(name): expected the range key to be refused")
        } catch SurrealError.invalidQuery {
        } catch {
            Issue.record("\(name): expected invalidQuery, got \(error)")
        }
    }
}

@Test
func integration_deleteReturnsTheDeletedRecords() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }
        for key in 1...3 {
            _ = try await client.create(recordID: SurrealRecordID(table: "item", id: .int(Int64(key))), content: Item(name: "i\(key)", qty: key))
        }

        let one = try await client.delete(recordID: SurrealRecordID(table: "item", id: .int(1)), as: Item.self)
        #expect(one?.name == "i1", "\(endpoint)")
        #expect(try await client.delete(Item.self, where: Item.Fields.name == "i2").map(\.name) == ["i2"], "\(endpoint)")
        #expect(try await client.deleteAll(Item.self).map(\.name) == ["i3"], "\(endpoint)")
        #expect(try await client.select(Item.self).isEmpty, "\(endpoint)")
    }
}
