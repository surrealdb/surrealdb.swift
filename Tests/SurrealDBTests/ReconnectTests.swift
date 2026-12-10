import Foundation
import Testing
@testable import SurrealDB

@Test
func ws_connectToDeadHostThrows() async throws {
    // Nothing listens on port 1. connect() used to "succeed" here.
    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:1",
        websocketOptions: .init(reconnectEnabled: false)
    )
    await #expect(throws: SurrealError.self) {
        try await client.connect()
    }
    await #expect(throws: SurrealError.self) {
        _ = try await client.queryRaw("RETURN 1;")
    }
}

@Test
func ws_backoffDoublesAndCaps() {
    let options = SurrealWebSocketOptions(reconnectBaseDelay: 0.5, reconnectMaxDelay: 3)
    #expect(WebSocketRPCEngine.backoffDelay(attempt: 1, options: options) == 0.5)
    #expect(WebSocketRPCEngine.backoffDelay(attempt: 2, options: options) == 1)
    #expect(WebSocketRPCEngine.backoffDelay(attempt: 3, options: options) == 2)
    #expect(WebSocketRPCEngine.backoffDelay(attempt: 4, options: options) == 3)
    #expect(WebSocketRPCEngine.backoffDelay(attempt: 100, options: options) == 3)
}

private func proxiedClient(
    _ proxy: TCPProxy,
    options: SurrealWebSocketOptions
) async throws -> SurrealClient {
    let client = try SurrealClient(endpoint: "ws://127.0.0.1:\(proxy.port)", websocketOptions: options)
    try await client.connect()
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    return client
}

@Test
func integration_wsReconnectsOnceAfterDrop() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try await proxiedClient(proxy, options: .init(reconnectBaseDelay: 0.05))
    defer { Task { await client.close() } }
    #expect(proxy.acceptedConnections == 1)

    proxy.dropConnections()

    let recovered = await eventually {
        (try? await client.queryRaw("RETURN 1;").first?.result) == .int(1)
    }
    #expect(recovered)

    // The receive and ping loops both see the drop; only one reconnect may run.
    try await Task.sleep(nanoseconds: 300_000_000)
    #expect(proxy.acceptedConnections == 2)
}

@Test
func integration_wsSendsARequestOnlyOnTheSocketItWasMeantFor() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let engine = WebSocketRPCEngine(
        endpoint: try Endpoint.normalizedRPCURL(from: "ws://127.0.0.1:\(proxy.port)"),
        clientOptions: .init(),
        wsOptions: .init(reconnectBaseDelay: 0.05),
        codec: makeWireCodec(.cbor, offersCBOR2: true)
    )
    try await engine.connect()
    defer { Task { await engine.close() } }
    let first = try #require(await engine.connectionIdentity())

    proxy.dropConnections()
    #expect(await eventually { await engine.connectionIdentity().map { $0 != first } ?? false })
    let second = try #require(await engine.connectionIdentity())

    // The new socket has none of the session a caller of the first set up.
    func ping(on connection: Int) async throws -> RPCResponseEnvelope {
        let request = RPCRequest(id: UUID().uuidString, method: "ping", params: nil, session: nil, txn: nil)
        return try await engine.send(request, session: SessionContext(), onConnection: connection)
    }
    await #expect(throws: SurrealError.self) { _ = try await ping(on: first) }
    #expect(try await ping(on: second).error == nil)
}

@Test
func integration_wsReconnectStopsAfterMaxAttempts() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try await proxiedClient(
        proxy,
        options: .init(maxReconnectAttempts: 3, reconnectBaseDelay: 0.02, reconnectMaxDelay: 0.05)
    )
    defer { Task { await client.close() } }

    proxy.setRejecting(true)
    proxy.dropConnections()

    // One original connection plus exactly three attempts.
    #expect(await eventually(timeout: 5) { proxy.acceptedConnections == 4 })
    try await Task.sleep(nanoseconds: 500_000_000)
    #expect(proxy.acceptedConnections == 4)

    await #expect(throws: SurrealError.self) {
        _ = try await client.queryRaw("RETURN 1;")
    }

    // connect() starts over once the host is back.
    proxy.setRejecting(false)
    try await client.connect()
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    #expect(try await client.queryRaw("RETURN 1;").first?.result == .int(1))
}

@Test
func integration_overlappingConnectsShareOneSocket() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try SurrealClient(endpoint: "ws://127.0.0.1:\(proxy.port)", websocketOptions: .init(reconnectBaseDelay: 0.05))
    defer { Task { await client.close() } }
    async let first: Void = client.connect()
    async let second: Void = client.connect()
    _ = try await (first, second)

    // One socket, not two with one leaked.
    #expect(proxy.acceptedConnections == 1)
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    #expect(try await client.queryRaw("RETURN 1;").first?.result == .int(1))
}

@Test
func integration_connectOnAConnectedClientKeepsItsSocket() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try await proxiedClient(proxy, options: .init(reconnectBaseDelay: 0.05))
    defer { Task { await client.close() } }

    let query = Task { try await client.queryRaw("SLEEP 300ms; RETURN 'done';") }
    try await Task.sleep(nanoseconds: 100_000_000)
    try await client.connect()

    // The request in flight is answered, on the socket it was sent on.
    #expect(try await query.value.last?.result == .string("done"))
    #expect(try await client.queryRaw("RETURN session::db();").first?.result == .string(IntegrationEnv.database))
    try await Task.sleep(nanoseconds: 300_000_000)
    #expect(proxy.acceptedConnections == 1)
}

@Test
func integration_connectTimesOutWhenHandshakeIsNeverAnswered() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    // Nothing is forwarded, so the handshake is never answered.
    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(pongTimeout: 0.5),
        websocketOptions: .init(reconnectEnabled: false)
    )
    proxy.setStalled(true)
    let started = Date()
    await #expect(throws: SurrealError.self) {
        try await client.connect()
    }
    #expect(Date().timeIntervalSince(started) < 5)
}

@Test
func tcpProxy_acceptsBothHostForms() {
    #expect(TCPProxy.hostAndPort("127.0.0.1:8123") == ("127.0.0.1", 8123))
    #expect(TCPProxy.hostAndPort("localhost") == ("localhost", 8000))
    #expect(TCPProxy.hostAndPort("http://127.0.0.1:8123") == ("127.0.0.1", 8123))
    #expect(TCPProxy.hostAndPort("ws://db.local:9000/rpc") == ("db.local", 9000))
    #expect(TCPProxy.hostAndPort("wss://db.example") == ("db.example", 443))
}

@Test
func integration_closeAbandonsAConnectStillInHandshake() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(pongTimeout: 60),
        websocketOptions: .init(reconnectEnabled: false)
    )
    defer { Task { await client.close() } }
    proxy.setStalled(true)
    let first = Task { try await client.connect() }
    try await Task.sleep(nanoseconds: 300_000_000)

    // close() ends the stalled attempt instead of leaving it to time out.
    let started = Date()
    await client.close()
    await #expect(throws: (any Error).self) {
        try await first.value
    }
    #expect(Date().timeIntervalSince(started) < 10)

    // And a later connect() starts afresh rather than joining it.
    proxy.setStalled(false)
    try await client.connect()
    try await authenticateIfNeeded(client)
    #expect(try await client.queryRaw("RETURN 1;").first?.result == .int(1))
}

@Test
func integration_cancellingConnectAbandonsTheHandshake() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(pongTimeout: 60),
        websocketOptions: .init(reconnectEnabled: false)
    )
    defer { Task { await client.close() } }
    proxy.setStalled(true)
    let attempt = Task { try await client.connect() }
    try await Task.sleep(nanoseconds: 300_000_000)

    let started = Date()
    attempt.cancel()
    await #expect(throws: (any Error).self) { try await attempt.value }
    #expect(Date().timeIntervalSince(started) < 10)

    proxy.setStalled(false)
    try await client.connect()
    try await authenticateIfNeeded(client)
    #expect(try await client.queryRaw("RETURN 1;").first?.result == .int(1))
}

@Test
func integration_callsDuringAReconnectWaitForIt() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    let client = try await proxiedClient(proxy, options: .init(reconnectBaseDelay: 0.05, reconnectMaxDelay: 0.1))
    defer { Task { await client.close() } }
    try await client.set("x", value: .int(42))

    proxy.setRejecting(true)
    proxy.dropConnections()
    #expect(await eventually {
        if case .reconnecting = client.connectionStatus { return true }
        return false
    })

    // Sent once the session is back on the new connection, not refused.
    let query = Task { try await client.queryRaw("RETURN [$x, session::db()];") }
    try await Task.sleep(nanoseconds: 300_000_000)
    proxy.setRejecting(false)
    let row = try await query.value.first
    #expect(row?.status == .ok)
    #expect(row?.result == .array([.int(42), .string(IntegrationEnv.database)]))
}
