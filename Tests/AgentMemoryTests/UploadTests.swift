import Foundation
import Testing
@testable import AgentMemory

@Suite struct UploadTests {
    private func client(_ http: MockHTTPClient) throws -> AgentMemory {
        let transport = try AgentMemoryTransport(endpoint: "https://api.memory.test", apiKey: "k", maxRetries: 0, client: http, sleeper: { _ in })
        return AgentMemory(context: "ctx", transport: transport)
    }

    /// The upload's body, as text.
    private func uploadBody(filename: String?, mimeType: String?) async throws -> String {
        let http = MockHTTPClient()
        let memory = try client(http)
        // The mock answers nothing, so the upload fails once its request is recorded.
        _ = try? await memory.documents.upload(file: .data(Data("hello".utf8), filename: filename, mimeType: mimeType), title: "T")
        return String(decoding: http.recorded.first?.body ?? Data(), as: UTF8.self)
    }

    @Test func aFilenameCannotEndItsQuotesOrStartAHeader() async throws {
        let body = try await uploadBody(filename: "my \"draft\".txt\"\r\nContent-Type: text/html\r\nX: \"b", mimeType: "text/plain")
        let disposition = "Content-Disposition: form-data; name=\"file\"; "
            + "filename=\"my %22draft%22.txt%22%0D%0AContent-Type: text/html%0D%0AX: %22b\"\r\n"
        #expect(body.contains(disposition))
        #expect(!body.contains("\r\nContent-Type: text/html"))
        #expect(!body.contains("\r\nX: "))
    }

    @Test func theFilePartCarriesTheMediaType() async throws {
        let body = try await uploadBody(filename: "returns.pdf", mimeType: "application/pdf")
        #expect(body.contains("filename=\"returns.pdf\"\r\nContent-Type: application/pdf\r\n"))
        #expect(body.contains("Content-Type: application/json\r\n\r\n{\"title\":\"T\"}\r\n"))
        #expect(!body.lowercased().contains("mime"))
    }

    @Test func uploadMetadataEncodesItsFieldsUnderTheAPIsNames() throws {
        let metadata = UploadMetadata(title: "T", source: "s", mimeType: "text/plain", scopes: [["org/acme"]])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(metadata), as: UTF8.self)
        #expect(json == "{\"mimeType\":\"text/plain\",\"scopes\":[[\"org/acme\"]],\"source\":\"s\",\"title\":\"T\"}")
    }

    @Test func escapingLeavesOtherCharactersAsTheyAre() {
        #expect(MultipartForm.escapeQuoted("résumé 50% (final).pdf") == "résumé 50% (final).pdf")
        #expect(MultipartForm.escapeQuoted("a\r\nb\nc\rd\"") == "a%0D%0Ab%0Ac%0Dd%22")
    }
}
