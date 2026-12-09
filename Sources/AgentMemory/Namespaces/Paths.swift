import Foundation

enum Paths {
    static func endUserBase(_ contextId: String) -> String {
        "/api/v1/\(AgentMemoryTransport.quotePath(contextId))"
    }
}

enum QueryItems {
    static func from(_ items: [(String, Any?)]) -> [URLQueryItem]? {
        var out: [URLQueryItem] = []
        for (name, value) in items {
            guard let value = value else { continue }
            out.append(URLQueryItem(name: name, value: "\(value)"))
        }
        return out.isEmpty ? nil : out
    }
}

extension JSONValue {
    /// Encodes a request body with its keys sorted, so equal payloads give
    /// equal bytes and an identical write derives the same idempotency key.
    static func encodeObject(_ object: [String: JSONValue]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(object)
    }
}
