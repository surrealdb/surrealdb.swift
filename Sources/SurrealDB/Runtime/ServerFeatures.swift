import Foundation

extension RPCQueryResult {
    /// The server's message for a failed statement.
    var errorMessage: String {
        if case .string(let message) = result {
            return message
        }
        return "Unknown query error"
    }
}

/// What `export(_:)` includes. Leave a field `nil` to use the server's
/// default, which includes everything.
public struct SurrealExportOptions: Sendable, Hashable {
    /// Which tables to export, definitions and records.
    public enum Tables: Sendable, Hashable {
        case all
        /// No tables at all. (Not `.none`, which Swift would read as
        /// `Optional.none` where a `Tables?` is expected, exporting
        /// everything.)
        case noTables
        case only([String])
        case excluding([String])
    }

    public var tables: Tables?
    /// Table records, as opposed to just their definitions.
    public var records: Bool?
    public var users: Bool?
    public var accesses: Bool?
    public var params: Bool?
    public var functions: Bool?
    public var analyzers: Bool?
    public var sequences: Bool?
    public var apis: Bool?
    public var buckets: Bool?

    public init(
        tables: Tables? = nil,
        records: Bool? = nil,
        users: Bool? = nil,
        accesses: Bool? = nil,
        params: Bool? = nil,
        functions: Bool? = nil,
        analyzers: Bool? = nil,
        sequences: Bool? = nil,
        apis: Bool? = nil,
        buckets: Bool? = nil
    ) {
        self.tables = tables
        self.records = records
        self.users = users
        self.accesses = accesses
        self.params = params
        self.functions = functions
        self.analyzers = analyzers
        self.sequences = sequences
        self.apis = apis
        self.buckets = buckets
    }

    /// The body `POST /export` takes. Fields left `nil` are omitted, so the
    /// server's default applies.
    var jsonObject: [String: Any] {
        var object: [String: Any] = [:]
        switch tables {
        case .all?: object["tables"] = true
        case .noTables?: object["tables"] = false
        case .only(let names)?: object["tables"] = names
        case .excluding(let names)?: object["tables"] = ["exclude": names]
        case nil: break
        }
        let flags: [(String, Bool?)] = [
            ("records", records), ("users", users), ("accesses", accesses), ("params", params),
            ("functions", functions), ("analyzers", analyzers),
            ("sequences", sequences), ("apis", apis), ("buckets", buckets),
        ]
        for (key, value) in flags {
            if let value { object[key] = value }
        }
        return object
    }
}

/// An HTTP method for a `DEFINE API` endpoint.
public enum SurrealAPIMethod: String, Sendable, Hashable, CaseIterable {
    case get, post, put, patch, delete, trace
}

/// The response from a `DEFINE API` endpoint called with `api(_:)`.
public struct SurrealAPIResponse: Sendable, Hashable {
    public let status: Int
    public let headers: [String: String]
    public let body: SurrealValue

    public init(status: Int, headers: [String: String], body: SurrealValue) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Decodes `body` as `T`.
    public func body<T: Decodable>(as type: T.Type) throws -> T {
        try body.decode(type)
    }
}

extension SurrealClientCore {
    /// Calls a server-side function by name, such as `fn::greet` or
    /// `string::len`, as the query `name<version>(arguments)` with the
    /// arguments bound, so that over HTTP it sees the session's variables.
    func run(_ name: String, version: String?, arguments: [SurrealValue], session: SessionID?) async throws -> SurrealValue {
        // Written into the query, so each must be what it claims to be.
        guard name.range(of: "^[a-zA-Z0-9_:]+$", options: .regularExpression) != nil else {
            throw SurrealError.invalidQuery("Invalid function name: \(name)")
        }
        if let version, version.range(of: "^[0-9.]+$", options: .regularExpression) == nil {
            throw SurrealError.invalidQuery("Invalid function version: \(version)")
        }
        var bindings: [String: SurrealValue] = [:]
        for (index, argument) in arguments.enumerated() {
            bindings["_run_arg\(index)"] = argument
        }
        let parameters = arguments.indices.map { "$_run_arg\($0)" }.joined(separator: ", ")
        let versioned = version.map { "\(name)<\($0)>" } ?? name
        let results = try await queryRaw("\(versioned)(\(parameters));", bindings: bindings, session: session)
        if let cause = Self.rootCause(of: results) { throw cause }
        guard let result = results.first?.result else {
            throw SurrealError.invalidResponse("Expected the result of \(name).")
        }
        return result
    }

    /// Calls a `DEFINE API` endpoint through the server's `/api/:ns/:db/:path`
    /// route, as the session, whichever transport the client uses: unlike
    /// `api::invoke`, it needs no permission to run queries.
    func api(
        _ path: String,
        method: SurrealAPIMethod,
        body: SurrealValue?,
        headers: [String: String],
        query: [String: String],
        session: SessionID?
    ) async throws -> SurrealAPIResponse {
        guard let http else {
            throw SurrealError.unsupportedFeature("api needs the server's HTTP endpoint.")
        }
        try await awaitConnection()
        guard isConnected else {
            throw SurrealError.notConnected
        }
        let context = try sessionContext(for: session)
        guard let namespace = context.namespace, let database = context.database else {
            throw SurrealError.invalidQuery("api(_:) needs a namespace and database: select them with use(namespace:database:).")
        }
        let segments = [namespace, database] + path.split(separator: "/").map(String.init)
        if segments.contains(where: { $0 == "." || $0 == ".." }) {
            throw SurrealError.invalidQuery("An API path, namespace or database can't be . or ..")
        }
        if method == .get && body != nil {
            throw SurrealError.invalidQuery("A GET request can't have a body.")
        }

        let requestType = Self.mediaType(headers.first { $0.key.lowercased() == "content-type" }?.value) ?? "application/cbor"
        let data: Data?
        switch body {
        case nil:
            data = nil
        case let body? where requestType == "application/cbor":
            data = try CBORSurrealCodec.encodeValue(body)
        case let body? where Self.isJSON(requestType):
            data = try JSONEncoder.surrealDefault.encode(body)
        case .string(let text)?:
            data = Data(text.utf8)
        case .bytes(let bytes)?:
            data = bytes
        default:
            throw SurrealError.invalidQuery("A body sent as \(requestType) must be a string or bytes.")
        }

        let (bytes, response) = try await http.api(
            segments, method: method.rawValue.uppercased(), body: data, headers: headers, query: query, session: context
        )
        let responseType = Self.mediaType(response.value(forHTTPHeaderField: "Content-Type"))
        let value: SurrealValue
        do {
            if bytes.isEmpty {
                value = .none
            } else if responseType == "application/cbor" {
                value = try CBORSurrealCodec.decodeValue(bytes)
            } else if let responseType, Self.isJSON(responseType) {
                value = try JSONDecoder.surrealDefault.decode(SurrealValue.self, from: bytes)
            } else if responseType?.hasPrefix("text/") == true {
                value = .string(String(decoding: bytes, as: UTF8.self))
            } else {
                value = .bytes(bytes)
            }
        } catch {
            throw SurrealError.invalidResponse("The API response isn't valid \(responseType ?? ""): \(error)")
        }
        var responseHeaders: [String: String] = [:]
        for case let (name as String, text as String) in response.allHeaderFields {
            responseHeaders[name.lowercased()] = text
        }
        return SurrealAPIResponse(status: response.statusCode, headers: responseHeaders, body: value)
    }

    /// The media type of a `Content-Type`, without its parameters.
    private static func mediaType(_ contentType: String?) -> String? {
        contentType?.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    private static func isJSON(_ type: String) -> Bool {
        type == "application/json" || type.hasSuffix("+json")
    }

    func importSQL(_ sql: String, session: SessionID?) async throws {
        guard let http else {
            throw SurrealError.unsupportedFeature("import needs the server's HTTP endpoint.")
        }
        // These go straight to URLSession, so check the client is connected
        // as the RPC engines do.
        try await awaitConnection()
        guard isConnected else {
            throw SurrealError.notConnected
        }
        try await http.importSQL(sql, session: sessionContext(for: session))
    }

    func export(_ options: SurrealExportOptions?, session: SessionID?) async throws -> String {
        guard let http else {
            throw SurrealError.unsupportedFeature("export needs the server's HTTP endpoint.")
        }
        // These go straight to URLSession, so check the client is connected
        // as the RPC engines do.
        try await awaitConnection()
        guard isConnected else {
            throw SurrealError.notConnected
        }
        return try await http.export(options, session: sessionContext(for: session))
    }
}
