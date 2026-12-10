import Foundation
import PotentCBOR
import Testing
@testable import SurrealDB

private struct Greeting: Decodable, Sendable, Equatable {
    let hello: String
    let q: [String: String]
    let got: [String: Int]
    let h: String
}

/// Answers every request with a 200 whose body is `ImportStub.body`, the way
/// servers before 3.3.1 answer `/import` even when statements failed.
private final class ImportStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test
func import_failedStatementsInA200AreReported() async throws {
    func row(_ status: String, _ result: SurrealValue) -> SurrealValue {
        .object(["status": .string(status), "time": .string("1ms"), "result": result])
    }
    ImportStub.body = try CBORSerialization.data(from: CBORSurrealCodec.toCBOR(.array([
        row("OK", .array([])),
        row("ERR", .string("Database record `keep:a` already exists")),
    ])))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ImportStub.self]
    let endpoints = HTTPEndpoints(
        rpcURL: URL(string: "http://127.0.0.1:1/rpc")!,
        timeout: 5,
        urlSession: URLSession(configuration: configuration)
    )

    do {
        try await endpoints.importSQL("OPTION IMPORT; CREATE keep:z; CREATE keep:a;", session: SessionContext())
        Issue.record("Expected importFailed")
    } catch SurrealError.importFailed(let failures) {
        #expect(failures.map(\.index) == [0])
        #expect(failures.first?.message.contains("keep:a") == true)
    }

    // A body that isn't a result list can't be trusted to mean success.
    ImportStub.body = Data("<html>proxy error</html>".utf8)
    await #expect(throws: SurrealError.self) {
        try await endpoints.importSQL("OPTION IMPORT;", session: SessionContext())
    }

    // A 200 with an empty result list is a clean import.
    ImportStub.body = try CBORSerialization.data(from: CBORSurrealCodec.toCBOR(.array([])))
    try await endpoints.importSQL("OPTION IMPORT;", session: SessionContext())
}

@Test
func importExport_requireAConnectedClient() async throws {
    let client = try SurrealClient(endpoint: "http://127.0.0.1:1")
    do {
        try await client.import("OPTION IMPORT;")
        Issue.record("Expected notConnected before connect()")
    } catch SurrealError.notConnected {}
    do {
        _ = try await client.export()
        Issue.record("Expected notConnected before connect()")
    } catch SurrealError.notConnected {}
}

@Test
func integration_importAfterCloseThrowsNotConnected() async throws {
    guard IntegrationEnv.enabled else { return }

    let client = try await integrationClient(httpEndpoint())
    await client.close()
    do {
        _ = try await client.export()
        Issue.record("Expected notConnected after close()")
    } catch SurrealError.notConnected {}
}

@Test
func exportOptions_onlySendsWhatWasSet() throws {
    #expect(SurrealExportOptions().jsonObject.isEmpty)
    let only = SurrealExportOptions(tables: .only(["a", "b"]), records: false).jsonObject
    #expect(only["tables"] as? [String] == ["a", "b"])
    #expect(only["records"] as? Bool == false)
    #expect(only.count == 2)
    let excluding = SurrealExportOptions(tables: .excluding(["c"])).jsonObject
    #expect((excluding["tables"] as? [String: [String]]) == ["exclude": ["c"]])
    #expect(SurrealExportOptions(tables: .noTables).jsonObject["tables"] as? Bool == false)
}

@Test
func integration_runCallsFunctions() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }

        #expect(try await client.run("string::len", arguments: [.string("abcd")]) == .int(4))
        _ = try await client.queryRaw(#"DEFINE FUNCTION fn::greet($name: string) { RETURN "hi " + $name; };"#)
        #expect(try await client.run("fn::greet", arguments: [.string("ada")], as: String.self) == "hi ada")
        await #expect(throws: SurrealError.self) {
            _ = try await client.run("fn::missing")
        }

        // The session's variables reach the function over HTTP too.
        _ = try await client.queryRaw("DEFINE FUNCTION fn::seex() { RETURN $x; };")
        try await client.set("x", value: .int(9))
        #expect(try await client.run("fn::seex") == .int(9), "\(endpoint)")

        // A name that isn't one is refused before anything is sent.
        do {
            _ = try await client.run("string::len(1); RETURN 2")
            Issue.record("Expected the name to be refused")
        } catch SurrealError.invalidQuery {}
        // A failing function throws the server's error, with its kind.
        do {
            _ = try await client.run("string::nope", arguments: [.string("x")])
            Issue.record("Expected an unknown function to fail")
        } catch let error as SurrealError {
            #expect(error.serverErrorKind != nil, "\(endpoint): \(error)")
        }
    }
}

@Test
func integration_apiInvokesDefinedEndpoints() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let client = try await integrationClient(endpoint)
        defer { Task { await client.close() } }

        // Over the HTTP route the body arrives as bytes and must leave as
        // bytes or text: the middleware reads and writes it as CBOR.
        _ = try await client.queryRaw("""
            DEFINE API "/greet/:name" FOR get, post MIDDLEWARE api::req::body("cbor"), api::res::body("cbor") THEN {
                RETURN {
                    status: 201,
                    body: { hello: $request.params.name, q: $request.query, got: $request.body, h: $request.headers["x-test"] },
                    headers: { "x-out": "yes" }
                };
            };
            """)

        let response = try await client.api(
            "/greet/ada",
            method: .post,
            body: .object(["a": .int(1)]),
            headers: ["x-test": "t"],
            query: ["k": "v"]
        )
        #expect(response.status == 201)
        #expect(response.headers["x-out"] == "yes")
        #expect(try response.body(as: Greeting.self) == Greeting(hello: "ada", q: ["k": "v"], got: ["a": 1], h: "t"))

        // Not defined for this method or path: a 404, not a thrown error.
        #expect(try await client.api("/greet/ada", method: .delete).status == 404)
        #expect(try await client.api("/missing").status == 404)
    }
}

@Test
func integration_apiNeedsNoQueryAccess() async throws {
    guard IntegrationEnv.enabled else { return }

    let admin = try await integrationClient(wsEndpoint())
    defer { Task { await admin.close() } }
    _ = try await admin.queryRaw("""
        DEFINE API OVERWRITE "/open" FOR get MIDDLEWARE api::res::body("cbor") PERMISSIONS FULL THEN { RETURN { status: 200, body: { open: true } }; };
        DEFINE API OVERWRITE "/text" FOR get PERMISSIONS FULL THEN { RETURN { status: 500, body: "bad" }; };
        DEFINE API OVERWRITE "/away" FOR get PERMISSIONS FULL THEN { RETURN { status: 302, headers: { location: "http://127.0.0.1:9/elsewhere" } }; };
        """)
    guard case .string(let database)? = try await admin.queryRaw("RETURN session::db();").first?.result else {
        Issue.record("Expected the admin's database")
        return
    }

    for endpoint in integrationEndpoints {
        // A guest, who may not run queries such as api::invoke.
        let guest = try SurrealClient(endpoint: endpoint)
        try await guest.connect()
        defer { Task { await guest.close() } }
        do {
            _ = try await guest.api("/open")
            Issue.record("\(endpoint): expected a namespace and database to be needed")
        } catch SurrealError.invalidQuery {}
        try await guest.use(namespace: IntegrationEnv.namespace, database: database)

        #expect(try await guest.api("/open").body == .object(["open": .bool(true)]), "\(endpoint)")
        let text = try await guest.api("/text")
        #expect(text.status == 500, "\(endpoint)")
        #expect(text.body == .bytes(Data("bad".utf8)), "\(endpoint)")
        // A redirect is the endpoint's answer, not followed.
        let away = try await guest.api("/away")
        #expect(away.status == 302, "\(endpoint)")
        #expect(away.headers["location"] == "http://127.0.0.1:9/elsewhere", "\(endpoint)")
    }
}

@Test
func integration_exportThenImportIntoAnotherDatabase() async throws {
    guard IntegrationEnv.enabled else { return }

    for endpoint in integrationEndpoints {
        let source = try await integrationClient(endpoint)
        defer { Task { await source.close() } }
        _ = try await source.queryRaw("""
            DEFINE TABLE keep SCHEMALESS;
            DEFINE TABLE skip SCHEMALESS;
            CREATE keep:a SET v = 1;
            CREATE keep:b SET v = 2;
            CREATE skip:c SET v = 3;
            DEFINE FUNCTION fn::f() { RETURN 1; };
            """)

        let everything = try await source.export()
        #expect(everything.contains("OPTION IMPORT;"))
        #expect(everything.contains("fn::f"))
        #expect(everything.contains("skip:c"))

        let dump = try await source.export(SurrealExportOptions(tables: .only(["keep"]), functions: false))
        #expect(dump.contains("keep:a"))
        #expect(!dump.contains("skip:c"))
        #expect(!dump.contains("fn::f"))

        let target = try await integrationClient(endpoint)
        defer { Task { await target.close() } }
        try await target.import(dump)
        let rows = try await target.queryRaw("SELECT VALUE v FROM keep ORDER BY v;").first?.result
        #expect(rows == .array([.int(1), .int(2)]))

        // Importing again: the records exist, so those statements fail and
        // the error lists them; nothing else is undone.
        do {
            try await target.import("OPTION IMPORT; CREATE keep:a SET v = 9; CREATE keep:z SET v = 26;")
            Issue.record("Expected importFailed")
        } catch SurrealError.importFailed(let failures) {
            #expect(failures.count == 1)
            #expect(failures.first?.message.contains("keep:a") == true)
        }
        #expect(try await target.queryRaw("SELECT VALUE v FROM keep:z;").first?.result == .array([.int(26)]))

        // A body that isn't an import dump is refused before anything runs.
        await #expect(throws: SurrealError.self) {
            try await target.import("CREATE keep:y;")
        }
    }
}

/// Answers `version` with whatever it's set to, optionally only once released.
private actor SettableVersionEngine: RPCEngine {
    var version: SurrealValue = .string("surrealdb-3.3.4")
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var asked = false

    func setVersion(_ value: SurrealValue) { version = value }
    func hold() { holding = true }
    func release() {
        holding = false
        held.forEach { $0.resume() }
        held = []
    }
    func connect() async throws {}
    func close() async {}
    func send(_ request: RPCRequest, session: SessionContext) async throws -> RPCResponseEnvelope {
        if request.method == "version" {
            asked = true
            if holding { await withCheckedContinuation { held.append($0) } }
        }
        return RPCResponseEnvelope(id: request.id, action: nil, result: request.method == "version" ? version : .null, error: nil)
    }
}

@Test
func importExport_failedReconnectLeavesTheClientDisconnected() async throws {
    let engine = SettableVersionEngine()
    let core = SurrealClientCore(
        engine: engine,
        http: HTTPEndpoints(rpcURL: URL(string: "http://127.0.0.1:1/rpc")!, timeout: 1),
        checkServerVersion: true
    )
    try await core.connect()
    await engine.setVersion(.int(3))
    await #expect(throws: SurrealError.self) { try await core.connect() }
    do {
        try await core.importSQL("OPTION IMPORT;", session: nil)
        Issue.record("Expected notConnected after a failed connect()")
    } catch SurrealError.notConnected {}
}

@Test
func importExport_closeDuringConnectLeavesTheClientDisconnected() async throws {
    let engine = SettableVersionEngine()
    let core = SurrealClientCore(
        engine: engine,
        http: HTTPEndpoints(rpcURL: URL(string: "http://127.0.0.1:1/rpc")!, timeout: 1),
        checkServerVersion: true
    )
    await engine.hold()
    let connecting = Task { try await core.connect() }
    #expect(await eventually { await engine.asked })

    // The version reply lands after close(): it mustn't reopen the client.
    await core.close()
    await engine.release()
    await #expect(throws: SurrealError.self) { try await connecting.value }
    do {
        try await core.importSQL("OPTION IMPORT;", session: nil)
        Issue.record("Expected notConnected after close()")
    } catch SurrealError.notConnected {}
}
