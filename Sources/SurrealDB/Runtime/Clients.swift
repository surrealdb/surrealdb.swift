import Foundation

/// A SurrealDB client whose transport is selected from the endpoint scheme.
///
/// `ws://` and `wss://` endpoints use the WebSocket engine, which supports live
/// queries and automatic reconnection. `http://` and `https://` endpoints use
/// the request/response HTTP engine, which does not support live queries; on
/// those endpoints `live(_:)` throws `SurrealError.unsupportedFeature`.
public actor SurrealClient: SurrealLiveQueryable, SurrealSessionScoped {
    private nonisolated let core: SurrealClientCore

    /// The transport selected for the endpoint.
    public enum Engine: Sendable, Equatable {
        case webSocket
        case http
    }

    /// The engine chosen from the endpoint scheme at initialisation.
    public nonisolated let engine: Engine

    /// This client is always scoped to the connection's default/root session.
    public nonisolated let id: SessionID? = nil

    public nonisolated var scope: SurrealScope {
        SurrealScope(core: core, session: nil, txn: nil)
    }

    public init(
        endpoint: String,
        wireProtocol: SurrealWireProtocol = .cbor,
        options: SurrealClientOptions = .init(),
        websocketOptions: SurrealWebSocketOptions = .init(),
        session: SessionContext = .init()
    ) throws {
        let rpcURL = try Endpoint.normalizedRPCURL(from: endpoint)
        let codec = makeWireCodec(wireProtocol, offersCBOR2: options.negotiatesCBOR2)
        let status = ConnectionStatusBroadcaster()

        let transport: any RPCEngine
        switch rpcURL.scheme?.lowercased() {
        case "ws", "wss":
            self.engine = .webSocket
            transport = WebSocketRPCEngine(
                endpoint: rpcURL,
                clientOptions: options,
                wsOptions: websocketOptions,
                codec: codec,
                status: status
            )
        case "http", "https":
            self.engine = .http
            transport = HTTPRPCEngine(
                endpoint: rpcURL,
                options: options,
                codec: codec
            )
        default:
            // Endpoint.normalizedRPCURL already rejects unknown schemes; this
            // keeps the switch exhaustive without a fatalError.
            throw SurrealError.invalidEndpoint(endpoint)
        }

        self.core = SurrealClientCore(
            engine: transport,
            sessionContext: session,
            http: HTTPEndpoints(rpcURL: rpcURL, timeout: options.requestTimeout),
            checkServerVersion: options.checkServerVersion,
            requestTimeout: options.requestTimeout,
            status: status
        )
        self.status = status
    }

    private nonisolated let status: ConnectionStatusBroadcaster

    /// Where the connection stands right now.
    public nonisolated var connectionStatus: SurrealConnectionStatus {
        status.current
    }

    /// A stream that starts with the current status and then yields each
    /// change: `.connecting` and `.connected` on `connect()`,
    /// `.reconnecting(attempt:)` while a WebSocket retries after a drop,
    /// `.connected` once it's back and sessions and live queries are
    /// restored, and `.disconnected` after `close()` or when retrying gives
    /// up. If you fall far behind, older updates are dropped in favour of the
    /// latest.
    public nonisolated func connectionStatusUpdates() -> AsyncStream<SurrealConnectionStatus> {
        status.updates()
    }

    public func connect() async throws {
        try await core.connect()
    }

    /// Closes the connection and forgets its state: the sign-in, the
    /// namespace and database, the variables and the sessions made with
    /// `newSession()`. A later `connect()` starts from the `SessionContext`
    /// the client was created with.
    public func close() async {
        await core.close()
    }

    /// Creates a new, blank session multiplexed over this same connection —
    /// its namespace, database, authentication, and variables all start
    /// empty. Only available on WebSocket endpoints.
    public func newSession() async throws -> SurrealSession {
        let id = try await core.createSession(cloneFrom: nil)
        return SurrealSession(core: core, id: id)
    }

    /// Lists the session ids currently attached to this connection (not
    /// including the default/root session). Only available on WebSocket
    /// endpoints.
    public func sessions() async throws -> [SessionID] {
        try await core.listSessions()
    }

    /// Re-attaches a handle to a session previously created by this client
    /// (e.g. an id returned from `sessions()`), without validating that it
    /// still exists. Session state is tracked per client instance, so ids
    /// from other clients or connections cannot be adopted here — operations
    /// on such a handle throw `SurrealError.invalidSession`, and its
    /// `isValid` reports `false`.
    public nonisolated func session(id: SessionID) -> SurrealSession {
        SurrealSession(core: core, id: id)
    }

    /// The CBOR dialect the connection uses (`cbor.2` once negotiated).
    func cborDialect() async -> CBORDialect? {
        await core.cborDialect()
    }

    /// The server's version, e.g. `"3.3.4"`.
    public func version() async throws -> String {
        try await core.version()
    }

    /// Checks the server's `/health` endpoint, throwing if it isn't healthy.
    /// Works for WebSocket endpoints too: it goes over HTTP to the same host.
    public func health() async throws {
        try await core.health()
    }
}
