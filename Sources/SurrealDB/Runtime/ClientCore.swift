import Foundation

actor SurrealClientCore {
    private let engine: any RPCEngine
    /// The session the client was created with, which each `connect()` after
    /// a `close()` starts from again.
    private let initialSession: SessionContext
    private var rootSession: SessionContext
    private var sessions: [SessionID: SessionContext] = [:]
    /// The server's refusal of a session's stored token (the root session's
    /// under `nil`), from when it was last sent on a new connection. The
    /// session is signed out on the server; its requests throw the refusal
    /// until it signs in or out again.
    private var refusedTokens: [SessionID?: RPCErrorObject] = [:]
    /// Sign each session out when its token expires (the root session's
    /// under `nil`).
    private var expiryTimers: [SessionID?: Task<Void, Never>] = [:]
    /// Requests on their way that set a session's token: signin, signup,
    /// authenticate and refresh.
    private var signInsInFlight: [SessionID?: Int] = [:]
    private var reconnectReplayTask: Task<Void, Never>?
    private var activeReplay: Task<Void, Never>?
    /// The connection the sessions were last sent to. Requests go to that
    /// connection only: a socket that replaced it holds none of their state
    /// until a replay has put it there.
    private var sessionConnection: Int?
    /// Open live streams, by a local token that stays the same when a
    /// reconnect gives the query a new server id.
    private var liveSubscriptions: [UUID: LiveSubscription] = [:]
    let http: HTTPEndpoints?
    /// Between a successful `connect()` and `close()`. The engines track
    /// this themselves; it's here for the raw HTTP routes, which bypass them.
    private(set) var isConnected = false
    /// Bumped by close(), so a connect() that resumes after one can tell
    /// it was cut short.
    private var closeCount = 0
    private let checkServerVersion: Bool
    /// Bounds how long a call waits for `connect()` or a reconnect to set the
    /// connection up.
    private let requestTimeout: TimeInterval
    let status: ConnectionStatusBroadcaster

    init(
        engine: any RPCEngine,
        sessionContext: SessionContext = .init(),
        http: HTTPEndpoints? = nil,
        checkServerVersion: Bool = false,
        requestTimeout: TimeInterval = 0,
        status: ConnectionStatusBroadcaster = ConnectionStatusBroadcaster()
    ) {
        self.status = status
        self.engine = engine
        self.initialSession = sessionContext
        self.rootSession = sessionContext
        self.http = http
        self.checkServerVersion = checkServerVersion
        self.requestTimeout = requestTimeout
    }

    /// Whether the server keeps per-session state (namespace, variables) for
    /// us. Over HTTP every request stands alone, so it's all sent each time.
    private var serverKeepsState: Bool {
        engine is any SessionCapableRPCEngine
    }

    func connect() async throws {
        // Connected, on a socket that is up: there is nothing to set up, and
        // doing it again would report .connecting and re-apply the session
        // to a connection that already has it.
        if isConnected, let liveEngine = engine as? any LiveRPCEngine, await liveEngine.connectionIdentity() != nil {
            return
        }
        // Connected again only once this attempt succeeds.
        isConnected = false
        let closes = closeCount
        status.send(.connecting)
        let liveEngine = engine as? any LiveRPCEngine
        var reconnects: AsyncStream<Void>?
        var connection: Int?
        do {
            try await engine.connect()
            connection = await liveEngine?.connectionIdentity()
            sessionConnection = connection
            // Subscribe before anything else awaits: a reconnect during the
            // version check or session setup below would otherwise be
            // dropped, leaving the new socket without the session.
            reconnects = await liveEngine?.reconnectEvents()
            if checkServerVersion {
                try ServerVersion.check(try await version(gated: false))
            }
            if serverKeepsState {
                // A SessionContext passed at init only exists locally until
                // it's applied to the new connection.
                try await apply(session: nil, context: rootSession)
            } else if let token = rootSession.accessToken {
                // Over HTTP the token goes with every request, and a refusal
                // there says only 401. Checked here, a refused token is
                // reported to each request as the server explained it, as
                // over WebSocket.
                try await apply(session: nil, context: SessionContext(accessToken: token))
            }
            scheduleExpiry(of: rootSession.accessToken, session: nil)
        } catch {
            await engine.close()
            status.send(.disconnected)
            throw error
        }
        // close() ran while this call was suspended: it has closed the engine
        // and reported .disconnected, so this attempt is over.
        guard closes == closeCount else {
            throw SurrealError.notConnected
        }
        isConnected = true

        // This call may have replaced an earlier connection (say, while it
        // was waiting to reconnect). Bring its sessions and live queries
        // across before returning, as a reconnect would.
        if serverKeepsState {
            for (id, context) in sessions {
                try? await sendAttach(id)
                await replay(session: id, context: context)
            }
        }
        if !liveSubscriptions.isEmpty {
            await resubscribeLiveQueries()
        }

        if let liveEngine, let reconnects {
            reconnectReplayTask?.cancel()
            reconnectReplayTask = Task { [weak self] in
                for await _ in reconnects {
                    guard let self else { return }
                    let connection = await liveEngine.connectionIdentity()
                    await self.beginReplay(on: connection)
                    // close() during the replay has already reported
                    // .disconnected; don't override it.
                    guard !Task.isCancelled, await self.isConnected else { return }
                    // Nor a drop during the replay, which reported
                    // .reconnecting; the next reconnect's replay reports
                    // .connected.
                    guard let connection else { continue }
                    let status = self.status
                    await liveEngine.ifConnectionIs(connection) { status.send(.connected) }
                }
            }
        }
        // Likewise if close() ran during the replay just above.
        guard closes == closeCount else {
            throw SurrealError.notConnected
        }
        if let liveEngine {
            // A drop since engine.connect() has reported .reconnecting (or
            // .disconnected) already; the reconnect's replay reports
            // .connected when there's a socket again.
            guard let connection else { return }
            let status = self.status
            await liveEngine.ifConnectionIs(connection) { status.send(.connected) }
        } else {
            status.send(.connected)
        }
    }

    func close() async {
        isConnected = false
        closeCount += 1
        reconnectReplayTask?.cancel()
        reconnectReplayTask = nil
        // The next connect() starts afresh: whoever signed in, and what they
        // selected and set, doesn't carry over.
        rootSession = initialSession
        sessions = [:]
        refusedTokens = [:]
        for timer in expiryTimers.values { timer.cancel() }
        expiryTimers = [:]
        await engine.close()
        status.send(.disconnected)
    }

    // MARK: - Session state lookup/mutation

    func sessionContext(for session: SessionID?) throws -> SessionContext {
        guard let session else {
            return rootSession
        }
        guard let context = sessions[session] else {
            throw SurrealError.invalidSession(session)
        }
        return context
    }

    private func setSessionContext(for session: SessionID?, _ mutate: (inout SessionContext) -> Void) {
        if let session {
            guard sessions[session] != nil else { return }
            mutate(&sessions[session]!)
        } else {
            mutate(&rootSession)
        }
    }

    func hasSession(_ id: SessionID) -> Bool {
        sessions[id] != nil
    }

    // MARK: - Session lifecycle

    func createSession(cloneFrom source: SessionID?) async throws -> SessionID {
        guard engine is any SessionCapableRPCEngine else {
            throw SurrealError.unsupportedFeature(
                "Sessions require a WebSocket endpoint (ws:// or wss://); the current endpoint uses HTTP."
            )
        }

        // The attach below goes to the engine directly, past rpc()'s gate.
        try await awaitConnection()
        let sourceContext = try sessionContext(for: source)
        if let source, let refusal = refusedTokens[source] {
            throw SurrealError.serverError(refusal)
        }
        let newID = SessionID()

        try await sendAttach(newID)
        sessions[newID] = SessionContext()

        do {
            if source != nil {
                if sourceContext.namespace != nil || sourceContext.database != nil {
                    try await use(namespace: sourceContext.namespace, database: sourceContext.database, session: newID)
                }
                if let token = sourceContext.accessToken {
                    try await authenticate(token, session: newID)
                }
                for (name, value) in sourceContext.variables {
                    try await set(name, value: value, session: newID)
                }
            }
        } catch {
            // Roll back the half-created session: detach server-side (the
            // local entry is still registered here, so performRPC resolves
            // it), then forget it locally. The original error wins.
            _ = try? await performRPC("detach", session: newID)
            sessions.removeValue(forKey: newID)
            throw error
        }

        return newID
    }

    func destroySession(_ id: SessionID) async throws {
        guard engine is any SessionCapableRPCEngine else {
            throw SurrealError.unsupportedFeature(
                "Sessions require a WebSocket endpoint (ws:// or wss://); the current endpoint uses HTTP."
            )
        }

        // Sent whatever the state of the session's token: closing it needs none.
        _ = try await rpc("detach", session: id, anonymous: true)
        sessions.removeValue(forKey: id)
        refusedTokens[id] = nil
        expiryTimers.removeValue(forKey: id)?.cancel()
    }

    func listSessions() async throws -> [SessionID] {
        guard engine is any SessionCapableRPCEngine else {
            throw SurrealError.unsupportedFeature(
                "Sessions require a WebSocket endpoint (ws:// or wss://); the current endpoint uses HTTP."
            )
        }

        let response = try await rpc("sessions", session: nil)
        guard case .array(let values) = response else {
            throw SurrealError.invalidResponse("Expected an array of session ids.")
        }

        return try values.map { value in
            switch value {
            case .uuid(let uuid):
                return SessionID(uuid)
            case .string(let raw):
                guard let uuid = UUID(uuidString: raw) else {
                    throw SurrealError.invalidResponse("Session id is not a UUID: \(raw)")
                }
                return SessionID(uuid)
            default:
                throw SurrealError.invalidResponse("Unexpected session id format.")
            }
        }
    }

    /// Sends the raw `attach` RPC. Can't route through `performRPC`: the id
    /// isn't registered in `sessions` yet at attach time (and during
    /// reconnect replay, re-attaching must not depend on lookup state).
    private func sendAttach(_ id: SessionID) async throws {
        let request = RPCRequest(id: UUID().uuidString.lowercased(), method: "attach", params: nil, session: id.rawValue.uuidString, txn: nil)
        let envelope = try await transmit(request, session: rootSession)
        if let error = envelope.error {
            throw SurrealError.serverError(error)
        }
    }

    /// Hands a request to the engine, for the connection the sessions were
    /// last sent to when the engine tells its connections apart.
    private func transmit(_ request: RPCRequest, session context: SessionContext) async throws -> RPCResponseEnvelope {
        if let sessionConnection, let liveEngine = engine as? any LiveRPCEngine {
            return try await liveEngine.send(request, session: context, onConnection: sessionConnection)
        }
        return try await engine.send(request, session: context)
    }

    // MARK: - Reconnect replay

    private func beginReplay(on connection: Int?) async {
        // Changed in one step with the gate below: the replay's requests go
        // to the new connection, and everyone else's wait for the replay.
        if let connection {
            sessionConnection = connection
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.replayAllSessions()
            await self.resubscribeLiveQueries()
        }
        activeReplay = task
        await task.value
        activeReplay = nil
    }

    private func replayAllSessions() async {
        await replay(session: nil, context: rootSession)
        for (id, context) in sessions {
            try? await sendAttach(id)
            await replay(session: id, context: context)
        }
    }

    /// Replays a session's stored state onto a freshly reconnected socket.
    /// Uses `performRPC` (not `rpc`) so the replay can't gate on itself, and
    /// skips the local context mutation the public `use`/`authenticate` do —
    /// the stored context already holds exactly the values being replayed.
    private func replay(session: SessionID?, context: SessionContext) async {
        try? await apply(session: session, context: context, stopOnError: false)
    }

    /// Sends a session's namespace, database, token and variables to the
    /// server. Throws on the first failure unless `stopOnError` is false, as
    /// for a reconnect, where one failed step shouldn't skip the rest.
    /// A token the server refuses is not a failure: the session is left
    /// signed out, the token forgotten and the refusal kept for its requests.
    private func apply(session: SessionID?, context: SessionContext, stopOnError: Bool = true) async throws {
        func step(_ method: String, _ params: [SurrealValue]) async throws {
            do {
                // The token to check is the parameter: over HTTP, a header
                // carrying it too would be refused before it's explained.
                _ = try await performRPC(method, params: params, session: session, anonymous: method == "authenticate")
            } catch SurrealError.serverError(let refusal) where method == "authenticate" {
                // The server would refuse this token every time. Throwing
                // would fail every connect(), and only a connected client
                // can sign in again.
                if (try? sessionContext(for: session))?.accessToken == context.accessToken {
                    setSessionContext(for: session) { $0.accessToken = nil }
                    refusedTokens[session] = refusal
                }
            } catch where !stopOnError {
                return
            }
        }
        if context.namespace != nil || context.database != nil {
            try await step(
                "use",
                [
                    context.namespace.map(SurrealValue.string) ?? .none,
                    context.database.map(SurrealValue.string) ?? .none,
                ]
            )
        }
        if let token = context.accessToken {
            try await step("authenticate", [.string(token)])
        }
        for (name, value) in context.variables {
            try await step("let", [.string(name), value])
        }
    }

    // MARK: - Session-scoped operations

    func use(namespace: String?, database: String?, session: SessionID?) async throws {
        _ = try await rpc(
            "use",
            params: [
                namespace.map(SurrealValue.string) ?? .none,
                database.map(SurrealValue.string) ?? .none,
            ],
            session: session
        )

        setSessionContext(for: session) { context in
            if let namespace {
                context.namespace = namespace
            }
            if let database {
                context.database = database
            }
        }
    }

    func signin(_ credentials: SignInCredentials, session: SessionID?) async throws -> AuthTokens {
        let context = try sessionContext(for: session)
        let payload = try credentials.payload(using: context)
        signInStarted(session)
        defer { signInEnded(session) }
        let response = try await rpc("signin", params: [payload], session: session, anonymous: true)

        let tokens = try parseAuthTokens(response)
        setAccessToken(tokens.access, session: session)
        return tokens
    }

    func signup(_ credentials: SignUpCredentials, session: SessionID?) async throws -> AuthTokens {
        let context = try sessionContext(for: session)
        let payload = try credentials.payload(using: context)
        signInStarted(session)
        defer { signInEnded(session) }
        let response = try await rpc("signup", params: [payload], session: session, anonymous: true)

        let tokens = try parseAuthTokens(response)
        setAccessToken(tokens.access, session: session)
        return tokens
    }

    // signin, signup and authenticate replace the stored token, so they're
    // sent without it: over HTTP a stale one gets the request refused.
    func authenticate(_ token: String, session: SessionID?) async throws {
        signInStarted(session)
        defer { signInEnded(session) }
        _ = try await rpc("authenticate", params: [.string(token)], session: session, anonymous: true)
        setAccessToken(token, session: session)
    }

    func invalidate(session: SessionID?) async throws {
        _ = try sessionContext(for: session)
        // Signing out is one of the answers to a refused token.
        refusedTokens[session] = nil
        // Over HTTP the token goes with each request: forgetting it is enough.
        if serverKeepsState {
            _ = try await rpc("invalidate", session: session)
        }
        setAccessToken(nil, session: session)
    }

    /// Stores the token the session now holds on the server, or none. A
    /// refusal of an earlier token no longer describes the session.
    private func setAccessToken(_ token: String?, session: SessionID?) {
        setSessionContext(for: session) { $0.accessToken = token }
        refusedTokens[session] = nil
        scheduleExpiry(of: token, session: session)
    }

    /// Signs the session out once `token` expires. Past its expiry the
    /// server keeps a WebSocket session signed in, and refuses every request
    /// that carries it over HTTP.
    private func scheduleExpiry(of token: String?, session: SessionID?) {
        expiryTimers.removeValue(forKey: session)?.cancel()
        guard let token, let expiry = AuthTokens(access: token).accessExpiry else { return }
        expiryTimers[session] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: expiry.timeIntervalSinceNow.sleepNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.expire(token, session: session)
        }
    }

    /// The server applies requests in the order they arrive, so an expiry's
    /// invalidate sent after a sign-in would sign out the token that sign-in
    /// sets. While one is on its way, the expiry waits for it to end.
    private func signInStarted(_ session: SessionID?) {
        signInsInFlight[session, default: 0] += 1
    }

    /// Re-arms the expiry of the token the session now holds: the new one,
    /// or after a failure the old one, which may have expired meanwhile.
    private func signInEnded(_ session: SessionID?) {
        signInsInFlight[session, default: 1] -= 1
        guard signInsInFlight[session] == 0 else { return }
        signInsInFlight[session] = nil
        // Expiry timers run while connected: close() stops them all.
        guard isConnected else { return }
        scheduleExpiry(of: (try? sessionContext(for: session))?.accessToken, session: session)
    }

    private func expire(_ token: String, session: SessionID?) async {
        guard signInsInFlight[session] == nil,
              (try? sessionContext(for: session))?.accessToken == token
        else { return }
        expiryTimers[session] = nil
        // Forgotten first, so that nothing sent from here on carries it, and
        // signed out even if the server can't be told now.
        setSessionContext(for: session) { $0.accessToken = nil }
        if serverKeepsState {
            _ = try? await rpc("invalidate", session: session)
        }
    }

    /// Defines `$name` on the server for this session (`let`). The value is
    /// also kept locally: it's replayed after a reconnect and copied into
    /// forks, and over HTTP, where the server keeps no session state, it's
    /// sent with every query instead.
    func set(_ name: String, value: SurrealValue, session: SessionID?) async throws {
        _ = try sessionContext(for: session)
        if serverKeepsState {
            _ = try await rpc("let", params: [.string(name), value], session: session)
        } else if Self.protectedVariables.contains(name) {
            // Sent with every query, it would fail each one. Refused here
            // with the error both 3.3 and 4.0 give a `let` of it.
            throw SurrealError.serverError(RPCErrorObject(
                code: -32603,
                kind: "Validation",
                message: "Cannot set protected variable: \(name)",
                details: .object(["kind": .string("InvalidParams")]),
                cause: nil
            ))
        }
        setSessionContext(for: session) { $0.variables[name] = value }
    }

    /// The names the server keeps for the session's own values.
    private static let protectedVariables: Set<String> = ["access", "auth", "session", "token"]

    func unset(_ name: String, session: SessionID?) async throws {
        _ = try sessionContext(for: session)
        if serverKeepsState {
            _ = try await rpc("unset", params: [.string(name)], session: session)
        }
        setSessionContext(for: session) { $0.variables.removeValue(forKey: name) }
    }

    // MARK: - Server information and auth lifecycle

    /// The server's version, without the `surrealdb-` prefix.
    func cborDialect() async -> CBORDialect? {
        await engine.cborDialect()
    }

    /// `gated: false` skips the wait for the connection, for use from
    /// `connect()` itself.
    func version(gated: Bool = true) async throws -> String {
        // Sent without the stored token: over HTTP a stale one would get the
        // request refused before connect() lets the caller re-authenticate.
        let response = gated
            ? try await rpc("version", session: nil, anonymous: true)
            : try await performRPC("version", session: nil, anonymous: true)
        switch response {
        case .string(let raw):
            return ServerVersion.strip(raw)
        case .object(let fields):
            // Newer servers answer { version, build, timestamp }.
            if case .string(let raw)? = fields["version"] {
                return ServerVersion.strip(raw)
            }
        default:
            break
        }
        throw SurrealError.invalidResponse("Expected a version string or object.")
    }

    /// Checks `GET /health`. Throws if the server isn't healthy.
    func health() async throws {
        guard let http else {
            throw SurrealError.unsupportedFeature("health() needs the server's HTTP endpoint.")
        }
        try await http.health()
    }

    /// The record of the signed-in user (`$auth`), or `NONE`.
    func info(session: SessionID?) async throws -> SurrealValue {
        try await rpc("info", session: session)
    }

    /// Exchanges a refresh token for a new token pair. The refresh token is
    /// single-use: the server revokes it.
    func refresh(_ tokens: AuthTokens, session: SessionID?) async throws -> AuthTokens {
        guard tokens.refresh != nil else {
            throw SurrealError.invalidCredentials("refresh() needs a refresh token; sign in with an access method that issues one.")
        }
        // Over HTTP the stored access token goes out as a Bearer header, and
        // the server rejects an expired one before reading the body. Leave it
        // off this request without forgetting it, in case refresh fails.
        signInStarted(session)
        defer { signInEnded(session) }
        let response = try await rpc("refresh", params: [tokens.surrealValue], session: session, anonymous: true)
        let refreshed = try parseAuthTokens(response)
        setAccessToken(refreshed.access, session: session)
        return refreshed
    }

    /// Revokes a refresh token so it can't be used again.
    func revoke(_ tokens: AuthTokens, session: SessionID?) async throws {
        guard tokens.refresh != nil else {
            throw SurrealError.invalidCredentials("revoke() needs a refresh token.")
        }
        // As for refresh: an expired access token must not block revoking.
        _ = try await rpc("revoke", params: [tokens.surrealValue], session: session, anonymous: true)
    }

    /// Authenticates with a token pair. If the access token has expired and
    /// there's a refresh token, refreshes the pair and returns the new one.
    func authenticate(_ tokens: AuthTokens, session: SessionID?) async throws -> AuthTokens {
        if tokens.refresh != nil, let expiry = tokens.accessExpiry, expiry <= Date() {
            return try await refresh(tokens, session: session)
        }
        do {
            try await authenticate(tokens.access, session: session)
            return tokens
        } catch let error as SurrealError where tokens.refresh != nil && error.isTokenExpired {
            // Expired between the check above and the server seeing it.
            return try await refresh(tokens, session: session)
        }
    }

    /// Clears the session on the server: namespace, database, authentication
    /// and variables.
    func reset(session: SessionID?) async throws {
        refusedTokens[session] = nil
        if serverKeepsState {
            _ = try await rpc("reset", session: session)
        }
        setSessionContext(for: session) { $0 = SessionContext() }
    }

    /// A query's bindings, plus the session's variables over HTTP, where the
    /// server doesn't hold them.
    func queryBindings(_ bindings: [String: SurrealValue], session: SessionID?) throws -> [String: SurrealValue] {
        let context = try sessionContext(for: session)
        var mergedBindings = serverKeepsState ? [:] : context.variables
        for (key, value) in bindings {
            mergedBindings[key] = value
        }
        return mergedBindings
    }

    func queryRaw(_ sql: String, bindings: [String: SurrealValue], session: SessionID?, txn: UUID? = nil) async throws -> [RPCQueryResult] {
        let mergedBindings = try queryBindings(bindings, session: session)

        let response = try await rpc(
            "query",
            params: [
                .string(sql),
                .object(mergedBindings),
            ],
            session: session,
            txn: txn
        )

        return try RPCWire.decodeQueryResults(from: response)
    }

    func transaction(
        _ build: (SurrealTransaction) throws -> Void,
        session: SessionID?
    ) async throws -> [RPCQueryResult] {
        let tx = SurrealTransaction()
        try build(tx)
        try tx.checkStatements()
        let (sql, bindings) = tx.build()
        let results = try await queryRaw(sql, bindings: bindings, session: session)
        if let cause = Self.rootCause(of: results) {
            throw cause
        }
        // The server reports a result for the BEGIN and the COMMIT too.
        guard results.count >= 2 else {
            throw SurrealError.invalidResponse("Expected results for BEGIN and COMMIT, got \(results.count) results.")
        }
        return Array(results.dropFirst().dropLast())
    }

    /// The error that made a query fail. Inside a transaction the server
    /// reports every other statement failed too, as not executed or
    /// cancelled, and a conflict arrives on the COMMIT, so the first error
    /// isn't necessarily the cause. Without such errors, the first one.
    static func rootCause(of results: [RPCQueryResult]) -> SurrealError? {
        let failed = results.filter { $0.status == .err }
        guard let first = failed.first else { return nil }
        let cause = failed.first { !isConsequence($0) } ?? first
        return .serverError(RPCErrorObject(code: nil, kind: cause.kind, message: cause.errorMessage, details: cause.details, cause: nil))
    }

    private static func isConsequence(_ row: RPCQueryResult) -> Bool {
        switch ServerErrorKind.parse(kind: row.kind, details: row.details) {
        case .query(.notExecuted?), .query(.cancelled?):
            return true
        default:
            // Servers without structured errors only send the message.
            return row.details == nil && row.errorMessage.hasPrefix("The query was not executed due to a ")
        }
    }

    func query<T: Decodable & Sendable>(_ query: SurrealQuery<T>, session: SessionID?, txn: UUID? = nil) async throws -> [T] {
        let results = try await queryRaw(query.sql, bindings: query.bindings, session: session, txn: txn)
        return try decodeQueryResults(results, as: T.self)
    }

    /// The records a query of one statement returns.
    func rows<Model: Decodable & Sendable>(_ query: SurrealQuery<[Model]>, session: SessionID?, txn: UUID?) async throws -> [Model] {
        try await self.query(query, session: session, txn: txn).first ?? []
    }

    func select<Model: SurrealModel & Decodable & Sendable>(
        _ model: Model.Type,
        where predicate: SurrealPredicate?,
        limit: Int?,
        start: Int?,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> [Model] {
        let query = SurrealDSL.select(model, where: predicate, limit: limit, start: start)
        return try await rows(query, session: session, txn: txn)
    }

    func create<Model: SurrealModel & Codable & Sendable>(_ value: Model, session: SessionID?, txn: UUID? = nil) async throws -> [Model] {
        let content = try SurrealValue.fromEncodable(value)
        let query = SurrealDSL.create(Model.self, bindings: ["content": content])
        return try await rows(query, session: session, txn: txn)
    }

    /// Record ids are always sent as bound values, never spliced into the
    /// statement text.
    private static let recordBinding = "_sdk_record"

    func select<Model: SurrealModel & Decodable & Sendable>(
        recordID: SurrealRecordID,
        as model: Model.Type,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> Model? {
        let query = SurrealQuery<[Model]>(sql: "SELECT * FROM type::record($\(Self.recordBinding));", bindings: [Self.recordBinding: .recordID(recordID)])
        return try await rows(query, session: session, txn: txn).first
    }

    func create<Model: SurrealModel & Codable & Sendable>(
        recordID: SurrealRecordID,
        content: Model,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> Model? {
        let payload = try SurrealValue.fromEncodable(content)
        let query = SurrealQuery<[Model]>(
            sql: "CREATE type::record($\(Self.recordBinding)) CONTENT $content;",
            bindings: [Self.recordBinding: .recordID(recordID), "content": payload]
        )
        return try await rows(query, session: session, txn: txn).first
    }

    func update<Model: SurrealModel & Codable & Sendable>(
        _ model: Model.Type,
        content: Model,
        where predicate: SurrealPredicate?,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> [Model] {
        let payload = try SurrealValue.fromEncodable(content)
        let query = SurrealDSL.update(model, where: predicate, bindings: ["content": payload])
        return try await rows(query, session: session, txn: txn)
    }

    func upsert<Model: SurrealModel & Codable & Sendable>(
        _ model: Model.Type,
        content: Model,
        where predicate: SurrealPredicate?,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> [Model] {
        let payload = try SurrealValue.fromEncodable(content)
        // A table-wide UPSERT with no WHERE inserts one new record rather
        // than touching the existing ones; `WHERE true` updates them all.
        let query = SurrealDSL.upsert(model, where: predicate ?? SurrealPredicate(raw: "true"), bindings: ["content": payload])
        return try await rows(query, session: session, txn: txn)
    }

    func delete<Model: SurrealModel & Decodable & Sendable>(
        _ model: Model.Type,
        where predicate: SurrealPredicate?,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> [Model] {
        let query = SurrealDSL.delete(model, where: predicate)
        return try await rows(query, session: session, txn: txn)
    }

    func update<Model: SurrealModel & Codable & Sendable>(
        recordID: SurrealRecordID,
        content: Model,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> Model? {
        let payload = try SurrealValue.fromEncodable(content)
        let query = SurrealQuery<[Model]>(
            sql: "UPDATE type::record($\(Self.recordBinding)) CONTENT $content;",
            bindings: [Self.recordBinding: .recordID(recordID), "content": payload]
        )
        return try await rows(query, session: session, txn: txn).first
    }

    func upsert<Model: SurrealModel & Codable & Sendable>(
        recordID: SurrealRecordID,
        content: Model,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> Model? {
        let payload = try SurrealValue.fromEncodable(content)
        let query = SurrealQuery<[Model]>(
            sql: "UPSERT type::record($\(Self.recordBinding)) CONTENT $content;",
            bindings: [Self.recordBinding: .recordID(recordID), "content": payload]
        )
        return try await rows(query, session: session, txn: txn).first
    }

    func delete<Model: SurrealModel & Decodable & Sendable>(
        recordID: SurrealRecordID,
        as model: Model.Type,
        session: SessionID?,
        txn: UUID? = nil
    ) async throws -> Model? {
        let query = SurrealQuery<[Model]>(sql: "DELETE type::record($\(Self.recordBinding)) RETURN BEFORE;", bindings: [Self.recordBinding: .recordID(recordID)])
        return try await rows(query, session: session, txn: txn).first
    }

    /// Opens an interactive transaction (`begin`) and returns its id.
    /// Statements sent with that id in `txn` run inside it until `commit` or
    /// `cancel`. The server only allows this over WebSocket.
    func beginTransaction(session: SessionID?) async throws -> UUID {
        _ = try sessionContext(for: session)
        guard serverKeepsState else {
            throw SurrealError.unsupportedFeature(
                "Interactive transactions need a WebSocket connection. Over HTTP, use transaction { } to send the statements as one BEGIN ... COMMIT query."
            )
        }
        // Sent from a task of its own: if the caller is cancelled after the
        // server has opened the transaction, its id still comes back, and the
        // transaction is cancelled rather than left open. (A timeout resets
        // the socket, which ends every transaction on it.)
        let response = try await Task { try await self.rpc("begin", session: session) }.value
        var opened: UUID?
        switch response {
        case .uuid(let id):
            opened = id
        case .string(let text):
            opened = UUID(uuidString: text)
        default:
            break
        }
        guard let id = opened else {
            throw SurrealError.invalidResponse("Expected a transaction id from begin, got \(response.kindName).")
        }
        if Task.isCancelled {
            _ = await Task { try? await self.rpc("cancel", params: [.uuid(id)], session: session) }.value
            throw CancellationError()
        }
        return id
    }

    func commitTransaction(_ id: UUID, session: SessionID?) async throws {
        try Task.checkCancellation()
        // Once sent, a commit can't be called back. Wait for its reply from a
        // task of its own, so cancelling the caller can't report a failure
        // for writes that were made permanent.
        _ = try await Task { try await self.rpc("commit", params: [.uuid(id)], session: session) }.value
    }

    func cancelTransaction(_ id: UUID, session: SessionID?) async throws {
        _ = try await rpc("cancel", params: [.uuid(id)], session: session)
    }

    func kill(liveQueryID: UUID, session: SessionID?) async throws {
        _ = try await rpc("kill", params: [.uuid(liveQueryID)], session: session)
    }

    func rpc(_ method: String, params: [SurrealValue]? = nil, session: SessionID?, txn: UUID? = nil, anonymous: Bool = false) async throws -> SurrealValue {
        try await awaitConnection()
        // Another replay may have begun by the time one has been waited for.
        var waited: Task<Void, Never>?
        while let replay = activeReplay, replay != waited {
            await replay.value
            waited = replay
        }
        // Signed out by the server, not by the caller: running the request
        // without the authority the caller expects would hide that.
        if !anonymous, let refusal = refusedTokens[session] {
            throw SurrealError.serverError(refusal)
        }

        return try await performRPC(method, params: params, session: session, txn: txn, anonymous: anonymous)
    }

    /// Holds a call while `connect()` or a reconnect sets the connection
    /// up, so that it doesn't reach the server before the session does. It
    /// goes on once the client is connected, or disconnected, when it fails
    /// as any call made then does. `requestTimeout` and cancellation bound
    /// the wait.
    func awaitConnection() async throws {
        guard Self.isSettingUp(status.current) else { return }
        let status = self.status
        try await withTimeout(seconds: requestTimeout) {
            for await current in status.updates() where !Self.isSettingUp(current) { return }
        }
    }

    private static func isSettingUp(_ status: SurrealConnectionStatus) -> Bool {
        switch status {
        case .connecting, .reconnecting:
            return true
        case .connected, .disconnected:
            return false
        }
    }

    /// Ungated variant of `rpc`. The reconnect-replay path must use this
    /// directly: its own `use`/`authenticate` calls would otherwise hit the
    /// `activeReplay` gate above and await the replay task from within the
    /// replay task — deadlocking the whole client.
    /// `anonymous` leaves the stored access token off this one request (the
    /// HTTP engine sends it as a Bearer header).
    func performRPC(_ method: String, params: [SurrealValue]? = nil, session: SessionID?, txn: UUID? = nil, anonymous: Bool = false) async throws -> SurrealValue {
        var context = try sessionContext(for: session)
        if anonymous {
            context.accessToken = nil
        }
        let request = RPCRequest(
            id: UUID().uuidString.lowercased(),
            method: method,
            params: params,
            session: session?.rawValue.uuidString,
            txn: txn?.uuidString.lowercased()
        )

        let envelope = try await transmit(request, session: context)

        if let error = envelope.error {
            throw SurrealError.serverError(error)
        }

        return envelope.result ?? .null
    }

    private func parseAuthTokens(_ value: SurrealValue) throws -> AuthTokens {
        switch value {
        case .string(let token):
            return .init(access: token)
        case .object(let payload):
            let access = payload["access"].flatMap(extractString(_:))
                ?? payload["token"].flatMap(extractString(_:))
            guard let access else {
                throw SurrealError.invalidResponse("Missing access token in auth response.")
            }

            let refresh = payload["refresh"].flatMap(extractString(_:))
            return .init(access: access, refresh: refresh)
        default:
            throw SurrealError.invalidResponse("Unexpected auth response format.")
        }
    }

    private func extractString(_ value: SurrealValue) -> String? {
        if case .string(let string) = value {
            return string
        }
        return nil
    }

    private func decodeQueryResults<T: Decodable & Sendable>(
        _ results: [RPCQueryResult],
        as type: T.Type
    ) throws -> [T] {
        if let cause = Self.rootCause(of: results) {
            throw cause
        }
        return try results.map { try $0.result.decode(T.self) }
    }
}

extension SurrealClientCore {
    func live<T: Decodable & Sendable>(_ query: LiveQuery<T>, session: SessionID?) async throws -> AsyncStream<LiveEvent<T>> {
        let liveEngine = try requireLiveEngine()
        // The server captures session variables when the query registers.
        // Keep their values now, so a re-issue after a reconnect filters the
        // same way even if they've changed since.
        let context = try sessionContext(for: session)
        let captured = context.variables.merging(query.bindings) { _, explicit in explicit }
        // Registered from a task of its own: if the caller is cancelled after
        // the server has registered the query, its id still comes back, and
        // the query is killed rather than left running.
        let queryID = try await Task {
            try await self.registerLiveQuery(sql: query.sql, bindings: query.bindings, session: session, gated: true)
        }.value
        if Task.isCancelled {
            _ = await Task { try? await self.kill(liveQueryID: queryID, session: session) }.value
            throw CancellationError()
        }
        let subscription = LiveSubscription(
            query: LiveSubscription.Query(sql: query.sql, bindings: captured, namespace: context.namespace, database: context.database),
            session: session,
            serverID: queryID
        )
        return await stream(for: subscription, engine: liveEngine, as: T.self)
    }

    /// Attaches to a live query that's already running on this connection,
    /// such as one started with a raw `LIVE SELECT`. Notifications that
    /// arrived before this call are delivered first. The SDK doesn't know
    /// its query, so it can't re-issue it after a reconnect: the stream
    /// finishes instead.
    func liveOf<T: Decodable & Sendable>(_ queryID: UUID, session: SessionID?, as type: T.Type) async throws -> AsyncStream<LiveEvent<T>> {
        let liveEngine = try requireLiveEngine()
        _ = try sessionContext(for: session)
        // One stream per query id: a second would take over the first's
        // notifications and leave it hanging.
        guard !liveSubscriptions.values.contains(where: { $0.serverID == queryID }) else {
            throw SurrealError.unsupportedFeature("Live query \(queryID) already has a stream on this client.")
        }
        let subscription = LiveSubscription(query: nil, session: session, serverID: queryID)
        return await stream(for: subscription, engine: liveEngine, as: T.self)
    }

    private func requireLiveEngine() throws -> any LiveRPCEngine {
        guard let liveEngine = engine as? any LiveRPCEngine else {
            throw SurrealError.unsupportedFeature(
                "Live queries require a WebSocket endpoint (ws:// or wss://); the current endpoint uses HTTP."
            )
        }
        return liveEngine
    }

    private func stream<T: Decodable & Sendable>(
        for subscription: LiveSubscription,
        engine liveEngine: any LiveRPCEngine,
        as type: T.Type
    ) async -> AsyncStream<LiveEvent<T>> {
        let token = UUID()
        liveSubscriptions[token] = subscription
        let wireStream = await liveEngine.openLiveStream(for: subscription.serverID)
        let session = subscription.session

        let killed = KilledFlag()
        return AsyncStream { continuation in
            let forwardTask = Task {
                for await event in wireStream {
                    continuation.yield(Self.liveEvent(from: event, as: T.self))
                    if event.action == .killed {
                        // The server has already dropped it; don't KILL again.
                        killed.set()
                        break
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                forwardTask.cancel()
                Task {
                    // The server id changes when a reconnect re-issues the
                    // query, so look up the current one.
                    guard let queryID = await self.removeLiveSubscription(token) else { return }
                    if !killed.isSet {
                        try? await self.kill(liveQueryID: queryID, session: session)
                    }
                    await liveEngine.closeLiveStream(for: queryID)
                }
            }
        }
    }

    private static func liveEvent<T: Decodable & Sendable>(from event: LiveWireEvent, as type: T.Type) -> LiveEvent<T> {
        let decoded = event.action == .killed ? nil : try? event.payload.decode(T.self)
        var record: SurrealRecordID?
        switch event.record {
        case .recordID(let id)?:
            record = id
        case .string(let text)?:
            // The JSON wire format sends record ids as text.
            record = SurrealRecordID(parsing: text)
        default:
            break
        }
        return LiveEvent(
            queryID: event.queryID,
            action: event.action,
            recordID: event.recordID,
            record: record,
            rawPayload: event.payload,
            decoded: decoded
        )
    }

    private func removeLiveSubscription(_ token: UUID) -> UUID? {
        liveSubscriptions.removeValue(forKey: token)?.serverID
    }

    /// After a reconnect, and after the sessions have been replayed: re-issue
    /// every live query on the new connection and move its stream to the new
    /// id. A query that can't be re-issued (one attached with `liveOf`, or
    /// one whose session the server has signed out) has its stream finished.
    func resubscribeLiveQueries() async {
        guard let liveEngine = engine as? any LiveRPCEngine else { return }
        for (token, subscription) in liveSubscriptions {
            let oldID = subscription.serverID
            let newID: UUID
            do {
                guard let query = subscription.query else {
                    throw SurrealError.unsupportedFeature("liveOf streams can't be re-issued.")
                }
                // Re-issued now, it would run signed out.
                if let refusal = refusedTokens[subscription.session] {
                    throw SurrealError.serverError(refusal)
                }
                let sql = query.statement(in: try sessionContext(for: subscription.session))
                newID = try await registerLiveQuery(sql: sql, bindings: query.bindings, session: subscription.session, gated: false)
            } catch let error where Self.isTransportFailure(error) {
                // The connection dropped again. Keep the stream: the next
                // reconnect re-issues it.
                continue
            } catch {
                liveSubscriptions.removeValue(forKey: token)
                await liveEngine.closeLiveStream(for: oldID)
                continue
            }
            guard liveSubscriptions[token] != nil else {
                // The stream ended while the query was being re-issued.
                _ = try? await performRPC("kill", params: [.uuid(newID)], session: subscription.session)
                continue
            }
            liveSubscriptions[token]?.serverID = newID
            await liveEngine.moveLiveStream(from: oldID, to: newID)
        }
    }

    /// Whether `error` means the request didn't get an answer, rather than
    /// the server refusing it.
    private static func isTransportFailure(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        switch error as? SurrealError {
        // Not .timeout: the socket may be fine and no reconnect will come to
        // retry, so the stream would never hear from the query again.
        case .connectionLost?, .notConnected?:
            return true
        default:
            return false
        }
    }

    /// Runs a `LIVE SELECT` and returns its id. `gated: false` skips the
    /// reconnect-replay gate, for use from the replay itself.
    private func registerLiveQuery(sql: String, bindings: [String: SurrealValue], session: SessionID?, gated: Bool) async throws -> UUID {
        let response: SurrealValue
        if gated {
            response = try await rpc("query", params: [.string(sql), .object(queryBindings(bindings, session: session))], session: session)
        } else {
            response = try await performRPC("query", params: [.string(sql), .object(queryBindings(bindings, session: session))], session: session)
        }
        let results = try RPCWire.decodeQueryResults(from: response)

        // The last statement's: a re-issue can select a database first.
        guard let last = results.last else {
            throw SurrealError.invalidResponse("Expected live query registration result.")
        }
        if let cause = Self.rootCause(of: results) {
            throw cause
        }

        let candidate = last.result
        switch candidate {
        case .uuid(let uuid):
            return uuid
        case .string(let raw):
            if let uuid = UUID(uuidString: raw) {
                return uuid
            }
            throw SurrealError.invalidResponse("Live query id is not a UUID: \(raw)")
        case .array(let rows):
            if let first = rows.first {
                if case .uuid(let uuid) = first {
                    return uuid
                }
                if case .string(let raw) = first, let uuid = UUID(uuidString: raw) {
                    return uuid
                }
            }
            throw SurrealError.invalidResponse("Unable to parse live query identifier.")
        default:
            throw SurrealError.invalidResponse("Unexpected live query registration format.")
        }
    }
}

/// A live stream the core keeps alive across reconnects.
struct LiveSubscription: Sendable {
    struct Query: Sendable {
        let sql: String
        let bindings: [String: SurrealValue]
        /// What its session had selected when it started. The server runs a
        /// live query there, whatever the session selects later.
        let namespace: String?
        let database: String?

        /// The statement that re-issues it in a session with `current`
        /// selected: in the namespace and database it started in. A `USE`
        /// inside a query selects them for that query alone.
        func statement(in current: SessionContext) -> String {
            guard let namespace, let database,
                  namespace != current.namespace || database != current.database
            else { return sql }
            return "USE NS \(SurrealQL.escapeIdent(namespace)) DB \(SurrealQL.escapeIdent(database)); \(sql)"
        }
    }

    /// `nil` for streams attached with `liveOf`, which can't be re-issued.
    let query: Query?
    let session: SessionID?
    /// The id the server knows the query by on the current connection.
    var serverID: UUID
}

/// Set once a live stream has seen `KILLED`.
private final class KilledFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
