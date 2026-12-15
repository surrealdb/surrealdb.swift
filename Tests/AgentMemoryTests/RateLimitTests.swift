import Foundation
import Testing
@testable import AgentMemory

@Suite struct RateLimitTests {
    @Test(arguments: ["Retry-After", "retry-after", "RETRY-AFTER", "Retry-after"])
    func retryAfterIsReadWhateverTheHeaderCase(name: String) {
        let error = AgentMemoryErrorFactory.fromResponse(status: 429, body: nil, headers: [name: "7"])
        #expect(error.kind == .rateLimit)
        #expect(error.retryAfter == 7)
    }
}
