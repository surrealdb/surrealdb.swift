import Foundation

enum JSONRPCCodec {
    private struct WireRequest: Encodable {
        let id: String
        let method: String
        let params: [SurrealValue]?
        let session: String?
        let txn: String?
    }

    private struct WireResponse: Decodable {
        let id: String?
        let action: String?
        let result: SurrealValue?
        let error: RPCErrorObject?
        let record: SurrealValue?
    }

    static func encode(_ request: RPCRequest) throws -> Data {
        var params = request.params
        if request.method == "query", let query = params, query.count == 2,
           case .string(var sql) = query[0], case .object(let variables) = query[1] {
            // JSON has no NONE, bytes, ranges or geometries, and sends a typed
            // value inside an array or object as plain text, so the query
            // gets those as SurrealQL literals in place of their parameters.
            for (name, value) in variables where needsInlining(value) {
                sql = SurrealQL.replaceParameter(name, with: value.sqlLiteral, in: sql)
            }
            params = [.string(sql), query[1]]
        }
        let wire = WireRequest(
            id: request.id,
            method: request.method,
            params: params,
            session: request.session,
            txn: request.txn
        )
        return try JSONEncoder.surrealDefault.encode(wire)
    }

    /// Whether JSON can't carry `value` as a bound variable: see `encode`.
    /// A record id whose key is a range would arrive as text, which no cast
    /// reads back as a range.
    private static func needsInlining(_ value: SurrealValue, nested: Bool = false) -> Bool {
        switch value {
        case .none, .bytes, .range, .geometry:
            return true
        case .recordID(let id):
            if case .range = id.id { return true }
            return nested
        case .datetime, .uuid, .decimal, .duration, .table, .file,
             .date, .time, .timestamp, .interval, .bigDecimal, .regex:
            return nested
        case .array(let values), .set(let values):
            return values.contains { needsInlining($0, nested: true) }
        case .object(let fields):
            return fields.values.contains { needsInlining($0, nested: true) }
        default:
            return false
        }
    }

    static func decodeRPCEnvelope(_ data: Data) throws -> RPCResponseEnvelope {
        let wire: WireResponse
        do {
            wire = try JSONDecoder.surrealDefault.decode(WireResponse.self, from: data)
        } catch {
            throw SurrealError.invalidResponse(
                "Failed to decode RPC envelope from JSON: \(error.localizedDescription)"
            )
        }
        return RPCResponseEnvelope(
            id: wire.id,
            action: wire.action,
            result: wire.result,
            error: wire.error,
            record: wire.record
        )
    }
}
