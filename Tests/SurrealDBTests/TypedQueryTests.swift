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

@Test
func integration_typedQueriesReturnOneResultPerStatement() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }

        let values = try await client.query(SurrealQuery<SurrealValue>(sql: "RETURN [1, 2]; RETURN 3; RETURN NONE; RETURN [[4]];"))
        let expected: [SurrealValue] = [.array([.int(1), .int(2)]), .int(3), .none, .array([.array([.int(4)])])]
        #expect(values == expected, "\(endpoint)")
        #expect(try await client.query(SurrealQuery<Int?>(sql: "RETURN NONE; RETURN 1;")) == [nil, 1], "\(endpoint)")

        let table = "tq_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let rows = try await client.query(SurrealQuery<[SurrealValue]>(sql: "CREATE \(table):1; CREATE \(table):2; SELECT VALUE id FROM \(table) ORDER BY id;"))
        #expect(rows.count == 3, "\(endpoint)")
        #expect(rows.last == [.recordID(SurrealRecordID(table: table, id: .int(1))), .recordID(SurrealRecordID(table: table, id: .int(2)))], "\(endpoint)")
    }
}

@Test
func integration_aTimedOutStatementReportsItsTimeout() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }
        _ = try await client.queryRaw("CREATE foo:1; CREATE foo:2;")
        do {
            _ = try await client.query(SurrealQuery<SurrealValue>(sql: "SELECT * FROM foo TIMEOUT 1ns;"))
            Issue.record("Expected the query to time out")
        } catch let error as SurrealError {
            guard case .query(.some(.timedOut(let duration)))? = error.serverErrorKind else {
                Issue.record("\(endpoint): \(error)")
                continue
            }
            #expect(duration == .init(seconds: 0, nanoseconds: 1), "\(endpoint)")
        }
    }
}
