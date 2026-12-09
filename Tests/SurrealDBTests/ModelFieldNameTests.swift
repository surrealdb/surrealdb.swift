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
