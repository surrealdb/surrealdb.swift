import Foundation
import Testing
@testable import SurrealDB

@Test
func integration_aSessionIsSignedOutWhenItsTokenExpires() async throws {
    guard IntegrationEnv.enabled, !shouldSkipSignin() else { return }

    let admin = try await integrationClient(wsEndpoint())
    defer { Task { await admin.close() } }
    _ = try await admin.queryRaw("DEFINE USER brief ON DATABASE PASSWORD 'pw' ROLES VIEWER DURATION FOR TOKEN 2s, FOR SESSION 1h;")
    guard case .array(let names)? = try await admin.queryRaw("RETURN [session::ns(), session::db()];").first?.result,
          case .string(let namespace) = names[0], case .string(let database) = names[1] else {
        Issue.record("Expected the admin's namespace and database")
        return
    }

    var clients: [(String, SurrealClient)] = []
    for endpoint in integrationEndpoints {
        let client = try SurrealClient(endpoint: endpoint)
        try await client.connect()
        try await client.use(namespace: namespace, database: database)
        _ = try await client.signin(.database(namespace: namespace, database: database, username: "brief", password: "pw"))
        #expect(try await client.queryRaw("RETURN $token.ID;").first?.result == .string("brief"), "\(endpoint)")
        clients.append((endpoint, client))
    }
    try await Task.sleep(nanoseconds: 3_000_000_000)

    for (endpoint, client) in clients {
        // Signed out: the query runs anonymously, which the server refuses.
        do {
            let rows = try await client.queryRaw("RETURN $token.ID;")
            Issue.record("\(endpoint): expected anonymous access to be refused, got \(rows)")
        } catch SurrealError.serverError(let refusal) {
            #expect(refusal.kind == "NotAllowed", "\(endpoint): \(refusal)")
        }
        try await client.invalidate()
        try await client.use(namespace: namespace, database: database)
        await client.close()
    }
}

/// Answers every request with NULL, and an `authenticate` of "held" or
/// "refused" after a pause, the second with a refusal. Logs each method as
/// it arrives.
private actor HeldSignInEngine: RPCEngine, SessionCapableRPCEngine {
    private(set) var methods: [String] = []

    func connect() async throws {}
    func close() async {}
    func send(_ request: RPCRequest, session: SessionContext) async throws -> RPCResponseEnvelope {
        methods.append(request.method)
        var error: RPCErrorObject?
        if request.method == "authenticate", case .string(let token)? = request.params?.first, token == "held" || token == "refused" {
            try await Task.sleep(nanoseconds: 800_000_000)
            if token == "refused" {
                error = RPCErrorObject(code: -32002, kind: "NotAllowed", message: "Refused", details: nil, cause: nil)
            }
        }
        return RPCResponseEnvelope(id: request.id, action: nil, result: .null, error: error)
    }
}

/// A token whose `exp` claim is `seconds` from now.
private func token(expiringIn seconds: TimeInterval) throws -> String {
    let claims = try JSONSerialization.data(withJSONObject: ["exp": Date().timeIntervalSince1970 + seconds])
    return "e30." + claims.base64EncodedString().replacingOccurrences(of: "=", with: "") + ".sig"
}

@Test
func tokenExpiry_waitsForASignInOnItsWay() async throws {
    let engine = HeldSignInEngine()
    let core = SurrealClientCore(engine: engine)
    try await core.connect()

    // The token expires while the next sign-in is on its way. An invalidate
    // sent then would reach the server after it and sign out its token.
    try await core.authenticate(try token(expiringIn: 0.3), session: nil)
    try await core.authenticate("held", session: nil)
    #expect(await engine.methods.contains("invalidate") == false)
    #expect(try await core.sessionContext(for: nil).accessToken == "held")

    // If that sign-in fails, the expired token is signed out after it.
    try await core.authenticate(try token(expiringIn: 0.3), session: nil)
    await #expect(throws: SurrealError.self) {
        try await core.authenticate("refused", session: nil)
    }
    let signedOut = await eventually { await engine.methods.last == "invalidate" }
    #expect(signedOut)
    #expect(try await core.sessionContext(for: nil).accessToken == nil)
    await core.close()
}

@Test
func integration_invalidateStaysLocalOverHTTP() async throws {
    guard IntegrationEnv.enabled else { return }

    // The server refuses this token on every request it carries, an
    // invalidate included, so signing out mustn't depend on it.
    let client = try SurrealClient(endpoint: httpEndpoint(), session: SessionContext(accessToken: "not.a.token"))
    try await client.connect()
    defer { Task { await client.close() } }
    try await client.invalidate()
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    #expect(try await client.queryRaw("RETURN 1;").first?.result == .int(1))
}

@Test
func integration_aRefusedStoredTokenIsReportedAlikeOverBothTransports() async throws {
    guard IntegrationEnv.enabled, !shouldSkipSignin() else { return }

    let admin = try await integrationClient(wsEndpoint())
    defer { Task { await admin.close() } }
    _ = try await admin.queryRaw("DEFINE USER fleeting ON DATABASE PASSWORD 'pw' ROLES VIEWER DURATION FOR TOKEN 1s, FOR SESSION 1h;")
    guard case .array(let names)? = try await admin.queryRaw("RETURN [session::ns(), session::db()];").first?.result,
          case .string(let namespace) = names[0], case .string(let database) = names[1] else {
        Issue.record("Expected the admin's namespace and database")
        return
    }
    let signer = try SurrealClient(endpoint: wsEndpoint())
    try await signer.connect()
    let expired = try await signer.signin(.database(namespace: namespace, database: database, username: "fleeting", password: "pw")).access
    await signer.close()
    try await Task.sleep(nanoseconds: 2_000_000_000)

    // Each request is refused with the server's reason for refusing the
    // token, which over HTTP only a check on connecting can learn.
    for endpoint in integrationEndpoints {
        for (token, reason) in [(expired, ServerErrorKind.NotAllowed.Auth.tokenExpired), ("not-a-jwt", .invalidAuth)] {
            let client = try SurrealClient(endpoint: endpoint, session: SessionContext(namespace: namespace, database: database, accessToken: token))
            try await client.connect()
            do {
                let rows = try await client.queryRaw("RETURN 1;")
                Issue.record("\(endpoint): expected the token to be refused, got \(rows)")
            } catch let error as SurrealError {
                #expect(error.serverErrorKind == .notAllowed(.auth(reason)), "\(endpoint): \(error)")
                #expect(error.isTokenExpired == (reason == .tokenExpired), "\(endpoint): \(error)")
            }
            await client.close()
        }
    }
}
