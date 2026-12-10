import Foundation
import Testing
@testable import SurrealDB

private struct EngineProbe: SurrealModel, Codable, Sendable {
    static let surrealTable = "engine_probe"
    let id: String?
    let name: String
}

@Test
func client_selectsWebSocketEngineForWSSchemes() throws {
    #expect(try SurrealClient(endpoint: "ws://localhost:8000").engine == .webSocket)
    #expect(try SurrealClient(endpoint: "wss://example.com").engine == .webSocket)
}

@Test
func client_selectsHTTPEngineForHTTPSchemes() throws {
    #expect(try SurrealClient(endpoint: "http://localhost:8000").engine == .http)
    #expect(try SurrealClient(endpoint: "https://example.com").engine == .http)
}

@Test
func client_rejectsUnknownSchemes() {
    #expect(throws: SurrealError.self) {
        _ = try SurrealClient(endpoint: "ftp://localhost:8000")
    }
    #expect(throws: SurrealError.self) {
        _ = try SurrealClient(endpoint: "not a url")
    }
}

@Test
func client_liveQueryOnHTTPThrowsUnsupportedFeature() async throws {
    let client = try SurrealClient(endpoint: "http://localhost:8000")
    await #expect(throws: SurrealError.self) {
        _ = try await client.live(SurrealDSL.live(EngineProbe.self))
    }
}

@Test
func endpoint_lowercasesTheScheme() throws {
    #expect(try Endpoint.normalizedRPCURL(from: "WS://127.0.0.1:8000").absoluteString == "ws://127.0.0.1:8000/rpc")
    #expect(try Endpoint.normalizedRPCURL(from: "Https://db.example/x").absoluteString == "https://db.example/x/rpc")
    #expect(Endpoint.asHTTP(try Endpoint.normalizedRPCURL(from: "WSS://db.example")).absoluteString == "https://db.example/rpc")
}
