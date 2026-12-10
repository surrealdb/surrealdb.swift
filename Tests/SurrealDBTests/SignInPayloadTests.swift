import Foundation
import Testing
@testable import SurrealDB

@Test
func signin_bearerSendsOnlyTheNamespaceAndDatabaseGiven() throws {
    let selected = SessionContext(namespace: "ns", database: "db")
    #expect(try SignInCredentials.accessBearer(access: "ac", key: "k").payload(using: selected)
        == .object(["ac": .string("ac"), "key": .string("k")]))
    #expect(try SignInCredentials.accessBearer(namespace: "n2", access: "ac", key: "k").payload(using: selected)
        == .object(["ac": .string("ac"), "key": .string("k"), "ns": .string("n2")]))
    #expect(throws: SurrealError.self) {
        try SignInCredentials.accessBearer(database: "d", access: "ac", key: "k").payload(using: selected)
    }
}

@Test
func integration_aNamespaceBearerKeySignsInWithADatabaseSelected() async throws {
    guard IntegrationEnv.enabled, !shouldSkipSignin() else { return }

    let admin = try await integrationClient(wsEndpoint())
    defer { Task { await admin.close() } }
    let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    let (access, user) = ("nb_\(suffix)", "nu_\(suffix)")
    let rows = try await admin.queryRaw("""
        DEFINE ACCESS \(access) ON NAMESPACE TYPE BEARER FOR USER DURATION FOR GRANT 1h, FOR TOKEN 1h, FOR SESSION 1h;
        DEFINE USER \(user) ON NAMESPACE PASSWORD 'pw' ROLES VIEWER;
        ACCESS \(access) ON NAMESPACE GRANT FOR USER \(user);
        """)
    defer { Task { _ = try? await admin.queryRaw("REMOVE ACCESS IF EXISTS \(access) ON NAMESPACE; REMOVE USER IF EXISTS \(user) ON NAMESPACE;") } }
    guard case .object(let grant)? = rows.last?.result, case .object(let details)? = grant["grant"],
          case .string(let key)? = details["key"] else {
        Issue.record("Expected a bearer key, got \(rows.map(\.result))")
        return
    }

    for endpoint in integrationEndpoints {
        let client = try SurrealClient(endpoint: endpoint)
        try await client.connect()
        try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
        _ = try await client.signin(.accessBearer(namespace: IntegrationEnv.namespace, access: access, key: key))
        // 3.3 drops the database a WebSocket session had when it signs in
        // at the namespace level.
        try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
        #expect(try await client.queryRaw("RETURN $token.ID;").first?.result == .string(user), "\(endpoint)")
        await client.close()
    }
}

@Test
func recordAccess_needsANamespaceAndDatabase() throws {
    let selected = SessionContext(namespace: "ns", database: "db")
    let expected: SurrealValue = .object(["name": .string("a"), "ac": .string("acc"), "ns": .string("ns"), "db": .string("db2")])
    #expect(try SignInCredentials.accessVariables(database: "db2", access: "acc", variables: ["name": .string("a")]).payload(using: selected) == expected)
    #expect(try SignUpCredentials.accessRecord(database: "db2", access: "acc", variables: ["name": .string("a")]).payload(using: selected) == expected)

    let unselected: [SessionContext] = [SessionContext(), SessionContext(namespace: "ns")]
    for session in unselected {
        #expect(throws: SurrealError.self) {
            try SignInCredentials.accessVariables(access: "acc", variables: [:]).payload(using: session)
        }
        #expect(throws: SurrealError.self) {
            try SignUpCredentials.accessRecord(access: "acc", variables: [:]).payload(using: session)
        }
    }
}

@Test
func recordAccess_refusesVariablesNamedLikeTheTarget() throws {
    let selected = SessionContext(namespace: "ns", database: "db")
    for name in ["ns", "NS", "Db", "aC"] {
        #expect(throws: SurrealError.self, "\(name)") {
            try SignInCredentials.accessVariables(access: "acc", variables: [name: .string("other")]).payload(using: selected)
        }
        #expect(throws: SurrealError.self, "\(name)") {
            try SignUpCredentials.accessRecord(access: "acc", variables: [name: .string("other")]).payload(using: selected)
        }
    }
}
