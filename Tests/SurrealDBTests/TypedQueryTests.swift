import Foundation
import Testing
@testable import SurrealDB

@Test
func integration_typedQueriesThrowTheFailingStatementsError() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }
        let table = "tq_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        _ = try await client.queryRaw("CREATE \(table):1;")

        // The statement that made the transaction fail, not those the
        // server reports as not executed or cancelled because of it.
        do {
            _ = try await client.query(SurrealQuery<SurrealValue>(sql: "BEGIN; CREATE \(table):10; CREATE \(table):1; CREATE \(table):11; COMMIT;"))
            Issue.record("Expected the transaction to fail")
        } catch let error as SurrealError {
            guard case .alreadyExists? = error.serverErrorKind else {
                Issue.record("\(endpoint): \(error)")
                continue
            }
        }
        // The server's error, even when an earlier result doesn't decode.
        do {
            _ = try await client.query(SurrealQuery<Int>(sql: "RETURN 'abc'; THROW 'later';"))
            Issue.record("Expected the query to fail")
        } catch let error as SurrealError {
            #expect(error.serverErrorKind == .thrown, "\(endpoint): \(error)")
        }
    }
}
