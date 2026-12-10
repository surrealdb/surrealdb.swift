import Testing
@testable import SurrealDB

@SurrealModel("user")
private struct RenamedUser: Codable, Sendable {
    var id: SurrealRecordID?
    var firstName: String
    var `default`: Bool
    var cached: Int = 0

    enum CodingKeys: String, CodingKey {
        case id
        case firstName = "first_name"
        case `default`
    }
}

@SurrealModel("likes")
private struct Likes: Codable, Sendable {
    var `in`: SurrealRecordID?
    var out: SurrealRecordID?
}

@Test
func model_fieldsNameTheKeysCodableStores() {
    #expect(RenamedUser.Fields.firstName.name == "first_name")
    #expect(RenamedUser.Fields.default.name == "default")
    #expect(RenamedUser.Fields.id.name == "id")
    #expect(Likes.Fields.in.name == "in")
    #expect(Likes.Fields.out.name == "out")
}

@SurrealModel("person")
private struct MacroPerson: Codable, Sendable {
    var id: SurrealRecordID?
    var age: Int
}

@Test
func macros_takeEveryArgument() {
    let selected = #select(MacroPerson.self, where: MacroPerson.Fields.age > 18, limit: 10)
    #expect(selected.sql.hasPrefix("SELECT * FROM `person` WHERE `age` > $_pv"))
    #expect(selected.sql.hasSuffix(" LIMIT 10;"))
    let deleted = #delete(MacroPerson.self, where: MacroPerson.Fields.age < 18)
    #expect(deleted.sql.contains("WHERE `age` < $_pv"))
}

@SurrealModel("caf\u{E9}\t")
private struct EscapedTable: Codable, Sendable {
    let name: String
}

@SurrealModel(#"raw\n"#)
private struct RawTable: Codable, Sendable {
    let name: String
}

@Test
func model_tableNameIsTheStringTheLiteralStandsFor() {
    #expect(EscapedTable.surrealTable == "caf\u{E9}\t")
    #expect(EscapedTable.surrealTable.unicodeScalars.count == 5)
    #expect(RawTable.surrealTable == #"raw\n"#)
}
