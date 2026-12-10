import Foundation
import Testing
@testable import SurrealDB

@Test
func transaction_scansTheKeywordOfEachStatement() {
    #expect(SurrealTransaction.statementKeywords("select 1; RETURN 2 ;; (3); create x") == ["SELECT", "RETURN", "", "CREATE"])
    #expect(SurrealTransaction.statementKeywords("RETURN 'BEGIN;'; -- COMMIT;\n/* CANCEL; */ IF true { RETURN 1; }") == ["RETURN", "IF"])
    #expect(SurrealTransaction.statementKeywords("`a;b`; ⟨c;d⟩; \"e\\\";\"") == ["", "", ""])
}

@Test
func transaction_refusesStatementsThatBreakIt() throws {
    func check(_ statements: [String]) throws {
        let tx = SurrealTransaction()
        for statement in statements { tx.append(statement) }
        try tx.checkStatements()
    }
    for statements in [["CREATE a:1", "COMMIT"], ["BEGIN; CREATE a:1"], ["cancel"], ["RETURN 1", "CREATE a:1"], ["RETURN 1; SELECT * FROM a"]] {
        #expect(throws: SurrealError.self, "\(statements)") { try check(statements) }
    }
    try check(["CREATE a:1", "RETURN 'COMMIT'"])
    try check(["SELECT * FROM a", "RETURN 1 -- then COMMIT;"])
}

@Test
func integration_transactionsThrowTheFailureAndReturnTheirStatements() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }

        let results = try await client.transaction { tx in
            tx.append("CREATE a:1 -- the first")
            tx.append("RETURN 2;")
        }
        #expect(results.map(\.status) == [.ok, .ok], "\(endpoint)")
        #expect(results.last?.result == .int(2), "\(endpoint)")

        await #expect(throws: SurrealError.self, "\(endpoint)") {
            _ = try await client.transaction { tx in
                tx.append("CREATE b:1")
                tx.append("CREATE a:1")
                tx.append("CREATE c:1")
            }
        }
        do {
            _ = try await client.transaction { tx in tx.append("CREATE a:1") }
        } catch let error as SurrealError {
            guard case .alreadyExists = error.serverErrorKind else {
                Issue.record("\(endpoint): expected the AlreadyExists cause, got \(error)")
                continue
            }
        }
        #expect(try await client.queryRaw("RETURN [record::exists(b:1), record::exists(c:1)];").first?.result == .array([.bool(false), .bool(false)]), "\(endpoint)")

        // Refused before anything is sent.
        await #expect(throws: SurrealError.self, "\(endpoint)") {
            _ = try await client.transaction { tx in
                tx.append("RETURN 1")
                tx.append("CREATE d:1")
            }
        }
        #expect(try await client.queryRaw("RETURN record::exists(d:1);").first?.result == .bool(false), "\(endpoint)")
    }
}

@Test
func transaction_renamesAClashingBindingToANameTheStatementDoesntUse() {
    // Dictionary order varies between instances, so repeat it.
    for _ in 0..<10 {
        let tx = SurrealTransaction()
        tx.append("RETURN $x;", bindings: ["x": .int(1)])
        tx.append("LET $x_tx2 = 4; RETURN [$x, $x_tx1, $x_tx2];", bindings: ["x": .int(2), "x_tx1": .int(3)])
        let (sql, bindings) = tx.build()
        let names = sql.components(separatedBy: "RETURN [")[1].components(separatedBy: "]")[0]
            .components(separatedBy: ", ").map { String($0.dropFirst()) }
        #expect(bindings[names[0]] == .int(2), "\(sql)")
        #expect(names[1] == "x_tx1" && bindings["x_tx1"] == .int(3), "\(sql)")
        #expect(names[2] == "x_tx2" && bindings["x_tx2"] == nil, "\(sql)")
    }
}
