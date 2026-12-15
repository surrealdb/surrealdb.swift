import Foundation

protocol RPCEngine: Actor {
    func connect() async throws
    func close() async
    func send(_ request: RPCRequest, session: SessionContext) async throws -> RPCResponseEnvelope
    /// The CBOR dialect in use: over WebSocket the one the handshake picked,
    /// over HTTP the one the last response came in. `nil` for JSON.
    func cborDialect() async -> CBORDialect?
}

extension RPCEngine {
    func cborDialect() async -> CBORDialect? { nil }
}

protocol LiveRPCEngine: RPCEngine {
    func openLiveStream(for queryID: UUID) async -> AsyncStream<LiveWireEvent>
    func closeLiveStream(for queryID: UUID) async
    /// Re-keys an open stream after its live query was re-issued under a new
    /// id, delivering anything already buffered for the new id.
    func moveLiveStream(from oldID: UUID, to newID: UUID) async

    /// Fires each time the engine successfully re-establishes a connection
    /// after an unexpected drop (not on the initial `connect()`). Consumers
    /// use this to replay session state (namespace/database/auth) that the
    /// server loses when a connection is re-established.
    func reconnectEvents() -> AsyncStream<Void>

    /// Identifies the open connection, or `nil` while there's none. It
    /// changes with every new socket, so a reconnect replay can tell whether
    /// the connection it restored is still the current one.
    func connectionIdentity() async -> Int?

    /// Runs `action` only if `identity` is still the open connection, with
    /// no chance for a drop to land between the check and the action.
    func ifConnectionIs(_ identity: Int, _ action: @Sendable () -> Void) async

    /// Sends `request` on connection `identity` only. Once another socket has
    /// taken its place this throws `SurrealError.notConnected`: the new
    /// socket holds none of the caller's session until a replay has put it
    /// there.
    func send(_ request: RPCRequest, session: SessionContext, onConnection identity: Int) async throws -> RPCResponseEnvelope
}

extension LiveRPCEngine {
    func connectionIdentity() async -> Int? { 0 }

    func ifConnectionIs(_ identity: Int, _ action: @Sendable () -> Void) async {
        if await connectionIdentity() == identity { action() }
    }

    func send(_ request: RPCRequest, session: SessionContext, onConnection identity: Int) async throws -> RPCResponseEnvelope {
        try await send(request, session: session)
    }
}

/// Marker for engines whose connections can multiplex more than one
/// server-side session (via `attach`/`detach`). Orthogonal to `LiveRPCEngine`
/// even though only `WebSocketRPCEngine` conforms to both today.
protocol SessionCapableRPCEngine: RPCEngine {}
