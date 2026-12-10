import Foundation

public struct SurrealClientOptions: Sendable {
    /// How long, in seconds, a request waits for its reply before it fails
    /// with ``SurrealError/timeout``. Zero (the default), a negative value or
    /// `.infinity` waits without limit.
    ///
    /// The limit is the client's alone: the server isn't told, and may still
    /// carry out a request the client stopped waiting for, so a write that
    /// timed out may have been applied. Cancelling the calling task is the
    /// same. To have the server stop a query, use SurrealQL's `TIMEOUT`
    /// clause.
    public var requestTimeout: TimeInterval
    /// Seconds between WebSocket pings, at least one. `.infinity` sends none.
    public var pingInterval: TimeInterval
    /// How long, in seconds, the server has to answer a WebSocket ping,
    /// including the one each connection opens with, before the connection
    /// is treated as dead. Zero, a negative value or `.infinity` waits
    /// without limit.
    public var pongTimeout: TimeInterval
    /// Whether `connect()` checks the server's version against
    /// ``ServerVersion/minimum`` and ``ServerVersion/maximum`` and refuses
    /// unsupported servers.
    public var checkServerVersion: Bool
    /// Whether to ask the server for `cbor.2`, the CBOR dialect SurrealDB 4.0
    /// adds for its sized numbers and for its dates, times, timestamps,
    /// intervals, bigdecimals and regexes. A server that doesn't speak it
    /// (anything before 4.0) answers in plain `cbor`, so this is safe to
    /// leave on.
    ///
    /// On `cbor.2`, a `u8` or `f32` column comes back as
    /// ``SurrealValue/sized(_:)``, and a `date` column as
    /// ``SurrealValue/date(daysSinceEpoch:)``. Turn this off to keep plain
    /// `cbor`, where the server widens them: sized numbers to `.int`,
    /// `.double` or (a `u64` above `Int64.max`) `.decimal`, and a date to
    /// `.datetime`. Typed decoding (`Decodable`) reads either.
    /// Only applies to ``SurrealWireProtocol/cbor``.
    public var negotiatesCBOR2: Bool

    public init(
        requestTimeout: TimeInterval = 0,
        pingInterval: TimeInterval = 30,
        pongTimeout: TimeInterval = 10,
        checkServerVersion: Bool = true,
        negotiatesCBOR2: Bool = true
    ) {
        self.requestTimeout = requestTimeout
        self.pingInterval = pingInterval
        self.pongTimeout = pongTimeout
        self.checkServerVersion = checkServerVersion
        self.negotiatesCBOR2 = negotiatesCBOR2
    }
}

public struct SurrealWebSocketOptions: Sendable {
    /// Whether to reconnect after the connection drops unexpectedly.
    public var reconnectEnabled: Bool
    /// How many reconnect attempts to make after a drop before giving up.
    /// The count starts again after each successful reconnect. A negative
    /// value (`-1`, the default) retries without limit; `0` never
    /// reconnects.
    public var maxReconnectAttempts: Int
    /// The delay before the first attempt; each later attempt doubles it.
    public var reconnectBaseDelay: TimeInterval
    /// The longest delay between two attempts.
    public var reconnectMaxDelay: TimeInterval

    public init(
        reconnectEnabled: Bool = true,
        maxReconnectAttempts: Int = -1,
        reconnectBaseDelay: TimeInterval = 0.5,
        reconnectMaxDelay: TimeInterval = 30
    ) {
        self.reconnectEnabled = reconnectEnabled
        self.maxReconnectAttempts = maxReconnectAttempts
        self.reconnectBaseDelay = reconnectBaseDelay
        self.reconnectMaxDelay = reconnectMaxDelay
    }
}

/// Identifies a logical session multiplexed over the same physical connection.
/// `nil` refers to the connection's default/root session.
public struct SessionID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue.uuidString }
}

public struct SessionContext: Sendable {
    public var namespace: String?
    public var database: String?
    public var accessToken: String?
    public var variables: [String: SurrealValue]

    public init(
        namespace: String? = nil,
        database: String? = nil,
        accessToken: String? = nil,
        variables: [String: SurrealValue] = [:]
    ) {
        self.namespace = namespace
        self.database = database
        self.accessToken = accessToken
        self.variables = variables
    }
}

public struct AuthTokens: Sendable, Hashable {
    public let access: String
    public let refresh: String?

    public init(access: String, refresh: String? = nil) {
        self.access = access
        self.refresh = refresh
    }

    /// When the access token expires, read from its JWT `exp` claim. `nil`
    /// if the token isn't a JWT or has no expiry. The signature isn't
    /// checked: this is only used to refresh early.
    public var accessExpiry: Date? {
        let parts = access.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? NSNumber
        else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    /// The `{ access, refresh }` object the server's `refresh` and `revoke`
    /// methods take.
    var surrealValue: SurrealValue {
        var object: [String: SurrealValue] = ["access": .string(access)]
        if let refresh {
            object["refresh"] = .string(refresh)
        }
        return .object(object)
    }
}

public enum SignInCredentials: Sendable {
    case root(username: String, password: String)
    case namespace(namespace: String, username: String, password: String)
    case database(namespace: String, database: String, username: String, password: String)
    /// A record user of the access method `access`, signed in with
    /// `variables`. Record access is defined on a database: the namespace
    /// and database are the ones given, or else the ones selected.
    case accessVariables(namespace: String? = nil, database: String? = nil, access: String, variables: [String: SurrealValue])
    /// A bearer key for the access method `access`, defined on the root, on
    /// `namespace`, or on `database` in `namespace`: give exactly the
    /// level it's defined on. The selected namespace and database aren't
    /// used.
    case accessBearer(namespace: String? = nil, database: String? = nil, access: String, key: String)

    func payload(using session: SessionContext) throws -> SurrealValue {
        switch self {
        case .root(let username, let password):
            return .object([
                "user": .string(username),
                "pass": .string(password),
            ])
        case .namespace(let namespace, let username, let password):
            return .object([
                "ns": .string(namespace),
                "user": .string(username),
                "pass": .string(password),
            ])
        case .database(let namespace, let database, let username, let password):
            return .object([
                "ns": .string(namespace),
                "db": .string(database),
                "user": .string(username),
                "pass": .string(password),
            ])
        case let .accessVariables(namespace, database, access, variables):
            return try recordAccessPayload(namespace: namespace, database: database, access: access, variables: variables, session: session)
        case let .accessBearer(namespace, database, access, key):
            // Only what's given: the level of the access method, which the
            // selected namespace and database don't tell.
            if database != nil && namespace == nil {
                throw SurrealError.invalidCredentials("Namespace is required whenever database is provided.")
            }
            var payload: [String: SurrealValue] = [
                "ac": .string(access),
                "key": .string(key),
            ]
            if let namespace {
                payload["ns"] = .string(namespace)
            }
            if let database {
                payload["db"] = .string(database)
            }
            return .object(payload)
        }
    }
}

public enum SignUpCredentials: Sendable {
    /// A new record user of the access method `access`, signed up with
    /// `variables`, as for ``SignInCredentials/accessVariables(namespace:database:access:variables:)``.
    case accessRecord(namespace: String? = nil, database: String? = nil, access: String, variables: [String: SurrealValue])

    func payload(using session: SessionContext) throws -> SurrealValue {
        switch self {
        case let .accessRecord(namespace, database, access, variables):
            return try recordAccessPayload(namespace: namespace, database: database, access: access, variables: variables, session: session)
        }
    }
}

/// The payload a record access sign-in or sign-up sends: `variables`, the
/// access method, and the namespace and database, given or selected.
private func recordAccessPayload(
    namespace: String?,
    database: String?,
    access: String,
    variables: [String: SurrealValue],
    session: SessionContext
) throws -> SurrealValue {
    guard let ns = namespace ?? session.namespace, let db = database ?? session.database else {
        throw SurrealError.invalidCredentials("Record access needs a namespace and a database: pass them, or select them with use().")
    }
    // The server takes the target from these names, NS before ns, so a
    // variable with one would choose it.
    if let name = variables.keys.first(where: { ["ns", "db", "ac"].contains($0.lowercased()) }) {
        throw SurrealError.invalidCredentials("A variable can't be named \(name): the server reads it as the namespace, database or access method.")
    }
    var payload = variables
    payload["ac"] = .string(access)
    payload["ns"] = .string(ns)
    payload["db"] = .string(db)
    return .object(payload)
}

public enum QueryResultStatus: String, Sendable, Codable {
    case ok = "OK"
    case err = "ERR"
}

public struct RPCQueryResult: Sendable, Codable {
    public let status: QueryResultStatus
    public let time: String
    public let result: SurrealValue
    public let type: String?
    public let kind: String?
    public let details: SurrealValue?
}

public enum LiveAction: String, Sendable, Codable {
    case create = "CREATE"
    case update = "UPDATE"
    case delete = "DELETE"
    case killed = "KILLED"
}

public struct LiveEvent<T: Decodable & Sendable>: Sendable {
    public let queryID: UUID
    /// What happened. `.killed` is the last event of a stream: the server
    /// ended the live query (`KILL`, removing its table, or losing access),
    /// and the stream finishes after delivering it.
    public let action: LiveAction
    /// The record id as text (`person:alice`), or `""` for `.killed`.
    public let recordID: String
    /// The record id, when the notification carries one.
    public let record: SurrealRecordID?
    public let rawPayload: SurrealValue
    public let decoded: T?

    public init(
        queryID: UUID,
        action: LiveAction,
        recordID: String,
        record: SurrealRecordID? = nil,
        rawPayload: SurrealValue,
        decoded: T?
    ) {
        self.queryID = queryID
        self.action = action
        self.recordID = recordID
        self.record = record
        self.rawPayload = rawPayload
        self.decoded = decoded
    }
}
