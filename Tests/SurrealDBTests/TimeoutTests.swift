import Foundation
import Testing
@testable import SurrealDB

private func stalledClient(_ scheme: String, proxy: TCPProxy, timeout: TimeInterval) async throws -> SurrealClient {
    let client = try SurrealClient(
        endpoint: "\(scheme)://127.0.0.1:\(proxy.port)",
        options: .init(requestTimeout: timeout, pingInterval: 60),
        websocketOptions: .init(reconnectEnabled: false)
    )
    try await client.connect()
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    return client
}

@Test
func timeout_anIntervalTooLongToCountInNanosecondsIsNotATrap() async throws {
    for seconds: TimeInterval in [.greatestFiniteMagnitude, 1e11, .infinity, .nan, -1, 0] {
        // The operation outlasts the start of the timer racing it.
        let value = try await withTimeout(seconds: seconds) {
            try await Task.sleep(nanoseconds: 20_000_000)
            return 1
        }
        #expect(value == 1, "\(seconds)")
    }
    #expect(TimeInterval(1.5).sleepNanoseconds == 1_500_000_000)
    #expect(TimeInterval.greatestFiniteMagnitude.sleepNanoseconds == 1_000_000_000_000_000_000)
    #expect(TimeInterval.infinity.sleepNanoseconds == 1_000_000_000_000_000_000)
    #expect(TimeInterval.nan.sleepNanoseconds == 0)
    #expect(TimeInterval(-1).sleepNanoseconds == 0)
}

@Test
func integration_wsRunsWithATimeoutAndPingIntervalThatNeverCome() async throws {
    guard IntegrationEnv.enabled else { return }

    for options in [
        SurrealClientOptions(requestTimeout: .greatestFiniteMagnitude),
        SurrealClientOptions(requestTimeout: 1e11),
        SurrealClientOptions(pingInterval: .infinity),
    ] {
        let client = try await integrationClient(wsEndpoint(), options: options)
        defer { Task { await client.close() } }
        #expect(try await client.queryRaw("RETURN 1;").first?.result == .int(1))
    }
}

@Test
func integration_requestsTimeOutWhenTheServerStopsAnswering() async throws {
    guard IntegrationEnv.canProxy else { return }

    for scheme in ["ws", "http"] {
        let proxy = TCPProxy(upstream: IntegrationEnv.host)
        try await proxy.start()
        defer { proxy.shutdown() }

        // The timeout also covers connect/signin/use, so leave room for a
        // loaded machine.
        let client = try await stalledClient(scheme, proxy: proxy, timeout: 5)
        defer { Task { await client.close() } }

        proxy.setStalled(true)
        let started = Date()
        // This used to wait forever on WebSocket.
        await #expect {
            _ = try await client.queryRaw("RETURN 1;")
        } throws: { error in
            if case SurrealError.timeout = error { return true }
            return false
        }
        #expect(Date().timeIntervalSince(started) < 20, "\(scheme) took too long to time out")
    }
}

@Test
func integration_cancellingAQueryReturnsPromptly() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }

    let client = try await stalledClient("ws", proxy: proxy, timeout: 60)
    defer { Task { await client.close() } }

    proxy.setStalled(true)
    let query = Task { try await client.queryRaw("RETURN 1;") }
    try await Task.sleep(nanoseconds: 200_000_000)

    let started = Date()
    query.cancel()
    await #expect(throws: CancellationError.self) {
        _ = try await query.value
    }
    #expect(Date().timeIntervalSince(started) < 2)
}

@Test
func integration_wsConnectTimesOutAgainstASilentHost() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    proxy.setStalled(true)

    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(pongTimeout: 0.5),
        websocketOptions: .init(reconnectEnabled: false)
    )
    let started = Date()
    await #expect(throws: SurrealError.self) {
        try await client.connect()
    }
    #expect(Date().timeIntervalSince(started) < 5)
}

@Test
func integration_aTimedOutStateChangeResetsTheSocket() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(requestTimeout: 5, pingInterval: 60),
        websocketOptions: .init(reconnectBaseDelay: 0.05)
    )
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    let before = proxy.acceptedConnections

    // A timed-out query leaves the socket alone...
    proxy.setStalled(true)
    await #expect(throws: SurrealError.self) { _ = try await client.queryRaw("RETURN 1;") }
    #expect(proxy.acceptedConnections == before)

    // ...but a timed-out `use` might still be applied, so the client starts
    // over on a new socket and replays the state it knows.
    await #expect(throws: SurrealError.self) {
        try await client.use(namespace: IntegrationEnv.namespace, database: "elsewhere")
    }
    proxy.setStalled(false)
    #expect(await eventually { proxy.acceptedConnections > before })
    #expect(await eventually {
        (try? await client.queryRaw("RETURN session::db();").first?.result) == .string(IntegrationEnv.database)
    })
}

@Test
func integration_aCancelledStateChangeWaitsForItsReply() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(requestTimeout: 60, pingInterval: 60),
        websocketOptions: .init(reconnectBaseDelay: 0.05)
    )
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    let before = proxy.acceptedConnections

    // Once sent, a `use` can't be called back: the server applies it whether
    // or not anyone waits for the reply. So the cancelled call waits, and
    // the socket and the other requests on it are left alone.
    proxy.setHeld(true)
    let query = Task { try await client.queryRaw("RETURN 'done';") }
    let use = Task { try await client.use(namespace: IntegrationEnv.namespace, database: "elsewhere") }
    try await Task.sleep(nanoseconds: 200_000_000)
    use.cancel()
    try await Task.sleep(nanoseconds: 200_000_000)
    proxy.setHeld(false)

    try await use.value
    #expect(try await query.value.first?.result == .string("done"))
    #expect(try await client.queryRaw("RETURN session::db();").first?.result == .string("elsewhere"))
    #expect(proxy.acceptedConnections == before)
}

@Test
func integration_aCancelledStateChangeWithNoTimeoutResetsTheSocket() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(requestTimeout: 0, pingInterval: 60),
        websocketOptions: .init(reconnectBaseDelay: 0.05)
    )
    try await client.connect()
    defer { Task { await client.close() } }
    try await authenticateIfNeeded(client)
    try await client.use(namespace: IntegrationEnv.namespace, database: IntegrationEnv.database)
    let before = proxy.acceptedConnections

    // Nothing bounds the wait for this `use`, which might still be applied,
    // so cancelling it starts over on a new socket with the state the
    // client knows.
    proxy.setStalled(true)
    let use = Task { try await client.use(namespace: IntegrationEnv.namespace, database: "elsewhere") }
    try await Task.sleep(nanoseconds: 200_000_000)
    use.cancel()
    await #expect(throws: CancellationError.self) { try await use.value }
    proxy.setStalled(false)
    #expect(await eventually { proxy.acceptedConnections > before })
    #expect(await eventually {
        (try? await client.queryRaw("RETURN session::db();").first?.result) == .string(IntegrationEnv.database)
    })
}

@Test
func integration_importAndExportOutlastTheRequestTimeout() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    let client = try await stalledClient("http", proxy: proxy, timeout: 1)
    defer { Task { await client.close() } }

    // Late past requestTimeout: the server stops a dump the client gives up on.
    proxy.setHeld(true)
    let imported = Task { try await client.import("OPTION IMPORT; UPSERT held:1;") }
    let exported = Task { try await client.export() }
    try await Task.sleep(nanoseconds: 2_000_000_000)
    proxy.setHeld(false)
    try await imported.value
    #expect(try await exported.value.contains("OPTION IMPORT;"))
}

@Test(.timeLimit(.minutes(1)))
func integration_pingsFindASilentServerWithNoRequestTimeout() async throws {
    guard IntegrationEnv.canProxy else { return }

    let proxy = TCPProxy(upstream: IntegrationEnv.host)
    try await proxy.start()
    defer { proxy.shutdown() }
    let client = try SurrealClient(
        endpoint: "ws://127.0.0.1:\(proxy.port)",
        options: .init(requestTimeout: 0, pingInterval: 1, pongTimeout: 1),
        websocketOptions: .init(reconnectEnabled: false)
    )
    try await client.connect()
    defer { Task { await client.close() } }

    // The query itself waits without limit; the unanswered ping ends it.
    proxy.setStalled(true)
    let started = Date()
    await #expect(throws: SurrealError.self) { _ = try await client.queryRaw("RETURN 1;") }
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test
func reconnect_retriesWithoutLimitByDefault() {
    #expect(SurrealWebSocketOptions().maxReconnectAttempts == -1)
}

@Test
func timeout_isOffByDefaultAndNotWorthRetryingBlindly() {
    #expect(SurrealClientOptions().requestTimeout == 0)
    #expect(!SurrealError.timeout.isTransient)
}
