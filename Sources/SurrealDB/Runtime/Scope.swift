import Foundation

/// The connection a call goes over, and the session and transaction on it
/// that the call runs in. A ``SurrealClient``, a ``SurrealSession`` and a
/// ``SurrealInteractiveTransaction`` each carry one. It has no public
/// members: only the SDK makes and reads it.
public struct SurrealScope: Sendable {
    let core: SurrealClientCore
    /// `nil` for the connection's default session.
    let session: SessionID?
    /// `nil` outside an interactive transaction.
    let txn: UUID?
}

/// A value whose calls run in one ``SurrealScope``: ``SurrealClient``,
/// ``SurrealSession`` and ``SurrealInteractiveTransaction``.
///
/// Its extension holds the calls all three share, the ones that read and
/// write records. On a client or a session each call is a statement of its
/// own; on an interactive transaction it joins the transaction.
public protocol SurrealScoped: Sendable {
    /// Where this value's calls run.
    var scope: SurrealScope { get }
}

extension SurrealScoped {
    /// Runs `query` and decodes the result of each statement as `T`, one per
    /// statement in order: the records of a `SELECT` are one `[Model]`, and
    /// a statement that returns nothing is `NONE`, so `T` must accept it
    /// (an optional, or `SurrealValue`). A failing statement
    /// throws the server's error as `SurrealError.serverError`; in a
    /// transaction, that of the statement that made it fail, not those the
    /// server then reports as not executed or cancelled.
    public func query<T: Decodable & Sendable>(_ query: SurrealQuery<T>) async throws -> [T] {
        try await scope.core.query(query, session: scope.session, txn: scope.txn)
    }

    public func queryRaw(_ sql: String, bindings: [String: SurrealValue] = [:]) async throws -> [RPCQueryResult] {
        try await scope.core.queryRaw(sql, bindings: bindings, session: scope.session, txn: scope.txn)
    }

    public func select<Model: SurrealModel & Decodable & Sendable>(
        _ model: Model.Type,
        where predicate: SurrealPredicate? = nil,
        limit: Int? = nil,
        start: Int? = nil
    ) async throws -> [Model] {
        try await scope.core.select(model, where: predicate, limit: limit, start: start, session: scope.session, txn: scope.txn)
    }

    public func select<Model: SurrealModel & Decodable & Sendable>(
        recordID: SurrealRecordID,
        as model: Model.Type
    ) async throws -> Model? {
        try await scope.core.select(recordID: oneRecord(recordID), as: model, session: scope.session, txn: scope.txn)
    }

    /// Selects the records whose ids are in `range`.
    public func select<Model: Decodable & Sendable>(
        range: SurrealRecordRange,
        as model: Model.Type
    ) async throws -> [Model] {
        try await scope.core.select(range: range, as: model, session: scope.session, txn: scope.txn)
    }

    public func create<Model: SurrealModel & Codable & Sendable>(_ value: Model) async throws -> [Model] {
        try await scope.core.create(value, session: scope.session, txn: scope.txn)
    }

    public func create<Model: SurrealModel & Codable & Sendable>(
        recordID: SurrealRecordID,
        content: Model
    ) async throws -> Model? {
        try await scope.core.create(recordID: oneRecord(recordID), content: content, session: scope.session, txn: scope.txn)
    }

    /// Replaces the content of every record matching `predicate`.
    ///
    /// The predicate is required, so that leaving it out can't replace every
    /// record in the table. Use ``updateAll(_:content:)`` when that's what
    /// you want.
    public func update<Model: SurrealModel & Codable & Sendable>(
        _ model: Model.Type,
        content: Model,
        where predicate: SurrealPredicate
    ) async throws -> [Model] {
        try await scope.core.update(model, content: content, where: predicate, session: scope.session, txn: scope.txn)
    }

    /// Replaces the content of every record in the table with `content`.
    public func updateAll<Model: SurrealModel & Codable & Sendable>(
        _ model: Model.Type,
        content: Model
    ) async throws -> [Model] {
        try await scope.core.update(model, content: content, where: nil, session: scope.session, txn: scope.txn)
    }

    public func update<Model: SurrealModel & Codable & Sendable>(
        recordID: SurrealRecordID,
        content: Model
    ) async throws -> Model? {
        try await scope.core.update(recordID: oneRecord(recordID), content: content, session: scope.session, txn: scope.txn)
    }

    /// Replaces the content of every record matching `predicate`, or creates
    /// a record if none match.
    ///
    /// The predicate is required: a table-wide `UPSERT` with no `WHERE`
    /// inserts a new record rather than touching the existing ones. Use
    /// `create(_:)` for that, or ``upsertAll(_:content:)`` to replace every
    /// record in the table.
    public func upsert<Model: SurrealModel & Codable & Sendable>(
        _ model: Model.Type,
        content: Model,
        where predicate: SurrealPredicate
    ) async throws -> [Model] {
        try await scope.core.upsert(model, content: content, where: predicate, session: scope.session, txn: scope.txn)
    }

    /// Replaces the content of every record in the table with `content`, or
    /// creates a record if the table is empty.
    public func upsertAll<Model: SurrealModel & Codable & Sendable>(
        _ model: Model.Type,
        content: Model
    ) async throws -> [Model] {
        try await scope.core.upsert(model, content: content, where: nil, session: scope.session, txn: scope.txn)
    }

    public func upsert<Model: SurrealModel & Codable & Sendable>(
        recordID: SurrealRecordID,
        content: Model
    ) async throws -> Model? {
        try await scope.core.upsert(recordID: oneRecord(recordID), content: content, session: scope.session, txn: scope.txn)
    }

    /// Inserts `values` into `Model`'s table in one statement and returns
    /// the inserted records.
    public func insert<Model: SurrealModel & Codable & Sendable>(_ values: [Model]) async throws -> [Model] {
        try await scope.core.insert(values, relation: false, session: scope.session, txn: scope.txn)
    }

    /// Inserts one record into `Model`'s table.
    public func insert<Model: SurrealModel & Codable & Sendable>(_ value: Model) async throws -> Model? {
        try await scope.core.insert([value], relation: false, session: scope.session, txn: scope.txn).first
    }

    /// Inserts edges into `Edge`'s table, which must be a relation table.
    /// Each edge needs `in` and `out` record ids.
    public func insertRelation<Edge: SurrealModel & Codable & Sendable>(_ edges: [Edge]) async throws -> [Edge] {
        try await scope.core.insert(edges, relation: true, session: scope.session, txn: scope.txn)
    }

    /// Merges `data` into a record, leaving fields it doesn't mention alone.
    /// `data` is usually a dictionary or a type with just the fields to
    /// change. A `nil` optional property is left out, so that field keeps
    /// its value; to clear a field, pass `SurrealValue.null` for it.
    public func merge<Model: Decodable & Sendable>(
        recordID: SurrealRecordID,
        with data: some Encodable & Sendable,
        as model: Model.Type
    ) async throws -> Model? {
        try await scope.core.merge(target: .recordID(oneRecord(recordID)), where: nil, data: SurrealValue.fromEncodable(data), as: model, session: scope.session, txn: scope.txn).first
    }

    /// Merges `data` into every record of `Model`'s table matching
    /// `predicate`.
    public func merge<Model: SurrealModel & Decodable & Sendable>(
        _ model: Model.Type,
        with data: some Encodable & Sendable,
        where predicate: SurrealPredicate
    ) async throws -> [Model] {
        try await scope.core.merge(target: .table(Model.surrealTable), where: predicate, data: SurrealValue.fromEncodable(data), as: model, session: scope.session, txn: scope.txn)
    }

    /// Merges `data` into every record whose id is in `range`.
    public func merge<Model: Decodable & Sendable>(
        range: SurrealRecordRange,
        with data: some Encodable & Sendable,
        as model: Model.Type
    ) async throws -> [Model] {
        try await scope.core.merge(target: range.surrealValue, where: nil, data: SurrealValue.fromEncodable(data), as: model, session: scope.session, txn: scope.txn)
    }

    /// Applies JSON Patch operations to a record. If any operation fails,
    /// including a `test`, the record is left unchanged and this throws.
    public func patch<Model: Decodable & Sendable>(
        recordID: SurrealRecordID,
        _ operations: [SurrealPatchOperation],
        as model: Model.Type
    ) async throws -> Model? {
        try await scope.core.patch(recordID: oneRecord(recordID), operations: operations, as: model, session: scope.session, txn: scope.txn)
    }

    /// Creates an `edge` record from `from` to `to` (`RELATE from->edge->to`)
    /// and returns it.
    public func relate<Edge: Decodable & Sendable>(
        _ from: SurrealRecordID,
        _ edge: String,
        _ to: SurrealRecordID,
        content: SurrealValue? = nil,
        as type: Edge.Type
    ) async throws -> Edge? {
        try await scope.core.relate(from: [from], edge: edge, to: [to], content: content, as: type, session: scope.session, txn: scope.txn).first
    }

    /// Creates an `edge` record from every record in `from` to every record
    /// in `to`.
    public func relate<Edge: Decodable & Sendable>(
        _ from: [SurrealRecordID],
        _ edge: String,
        _ to: [SurrealRecordID],
        content: SurrealValue? = nil,
        as type: Edge.Type
    ) async throws -> [Edge] {
        try await scope.core.relate(from: from, edge: edge, to: to, content: content, as: type, session: scope.session, txn: scope.txn)
    }

    /// Deletes every record matching `predicate`, returning them as they
    /// were.
    ///
    /// The predicate is required, so that leaving it out can't empty the
    /// table. Use ``deleteAll(_:)`` when that's what you want.
    public func delete<Model: SurrealModel & Decodable & Sendable>(
        _ model: Model.Type,
        where predicate: SurrealPredicate
    ) async throws -> [Model] {
        try await scope.core.delete(model, where: predicate, session: scope.session, txn: scope.txn)
    }

    /// Deletes every record in the table, returning them as they were.
    public func deleteAll<Model: SurrealModel & Decodable & Sendable>(
        _ model: Model.Type
    ) async throws -> [Model] {
        try await scope.core.delete(model, where: nil, session: scope.session, txn: scope.txn)
    }

    /// Deletes the record, returning it as it was, or `nil` if there was
    /// none.
    public func delete<Model: SurrealModel & Decodable & Sendable>(
        recordID: SurrealRecordID,
        as model: Model.Type
    ) async throws -> Model? {
        try await scope.core.delete(recordID: oneRecord(recordID), as: model, session: scope.session, txn: scope.txn)
    }

    /// Deletes the records whose ids are in `range`, returning them as they
    /// were.
    public func delete<Model: Decodable & Sendable>(
        range: SurrealRecordRange,
        as model: Model.Type
    ) async throws -> [Model] {
        try await scope.core.delete(range: range, as: model, session: scope.session, txn: scope.txn)
    }
}

/// The id a method that acts on one record is given. A range key stands for
/// every record in the range, which such a method would change and then
/// return only the first of.
private func oneRecord(_ id: SurrealRecordID) throws -> SurrealRecordID {
    if case .range = id.id {
        throw SurrealError.invalidQuery("A record id with a range key stands for many records. Pass a SurrealRecordRange to select(range:), merge(range:) or delete(range:), or write a query.")
    }
    return id
}

/// A ``SurrealScoped`` value that stands for a whole session:
/// ``SurrealClient``, for the connection's default session, and
/// ``SurrealSession``.
///
/// Its extension holds the calls that act on the session rather than on
/// records: the namespace and database, authentication, variables,
/// functions, import and export, live queries, and opening transactions.
/// It refines ``SurrealLiveQueryable`` so that these are the implementations
/// a conforming type gets for that protocol's requirements.
public protocol SurrealSessionScoped: SurrealScoped, SurrealLiveQueryable {}

extension SurrealSessionScoped {
    public func use(namespace: String?, database: String?) async throws {
        try await scope.core.use(namespace: namespace, database: database, session: scope.session)
    }

    public func signin(_ credentials: SignInCredentials) async throws -> AuthTokens {
        try await scope.core.signin(credentials, session: scope.session)
    }

    public func signup(_ credentials: SignUpCredentials) async throws -> AuthTokens {
        try await scope.core.signup(credentials, session: scope.session)
    }

    public func authenticate(_ token: String) async throws {
        try await scope.core.authenticate(token, session: scope.session)
    }

    public func invalidate() async throws {
        try await scope.core.invalidate(session: scope.session)
    }

    /// Authenticates with a token pair, refreshing it first if the access
    /// token has expired. Returns the pair now in use.
    @discardableResult
    public func authenticate(_ tokens: AuthTokens) async throws -> AuthTokens {
        try await scope.core.authenticate(tokens, session: scope.session)
    }

    /// Exchanges the refresh token for a new pair and authenticates with it.
    /// The old refresh token is revoked by the server.
    public func refresh(_ tokens: AuthTokens) async throws -> AuthTokens {
        try await scope.core.refresh(tokens, session: scope.session)
    }

    /// Revokes a refresh token so it can't be used again.
    public func revoke(_ tokens: AuthTokens) async throws {
        try await scope.core.revoke(tokens, session: scope.session)
    }

    /// The signed-in user's record (`$auth`), or `.none` when not signed in
    /// as a record user.
    public func info() async throws -> SurrealValue {
        try await scope.core.info(session: scope.session)
    }

    /// The signed-in user's record, decoded; `nil` when there isn't one.
    public func info<T: Decodable & Sendable>(as type: T.Type) async throws -> T? {
        let value = try await scope.core.info(session: scope.session)
        if value == .none || value == .null {
            return nil
        }
        return try value.decode(T.self)
    }

    /// Clears this session's namespace, database, authentication and
    /// variables, on the server and locally.
    public func reset() async throws {
        try await scope.core.reset(session: scope.session)
    }

    public func set(_ name: String, value: SurrealValue) async throws {
        try await scope.core.set(name, value: value, session: scope.session)
    }

    public func unset(_ name: String) async throws {
        try await scope.core.unset(name, session: scope.session)
    }

    public func transaction(
        _ build: @Sendable (SurrealTransaction) throws -> Void
    ) async throws -> [RPCQueryResult] {
        try await scope.core.transaction(build, session: scope.session)
    }

    /// Calls a server-side function by name, such as `fn::greet` or
    /// `string::len`, with `arguments`. `version` picks a version of a
    /// `DEFINE MODEL` function. The call is sent as a query, so the function
    /// sees the session's variables over both transports. A failure throws
    /// the server's error as `SurrealError.serverError`; a name made of
    /// anything but letters, digits, `_` and `:`, or a version of anything
    /// but digits and dots, is refused with `SurrealError.invalidQuery`.
    public func run(_ name: String, version: String? = nil, arguments: [SurrealValue] = []) async throws -> SurrealValue {
        try await scope.core.run(name, version: version, arguments: arguments, session: scope.session)
    }

    /// Calls a server-side function and decodes its result as `T`.
    public func run<T: Decodable>(
        _ name: String,
        version: String? = nil,
        arguments: [SurrealValue] = [],
        as type: T.Type
    ) async throws -> T {
        try await scope.core.run(name, version: version, arguments: arguments, session: scope.session).decode(type)
    }

    /// Calls a `DEFINE API` endpoint on the selected database through the
    /// server's HTTP `/api` route, as this session, whichever transport the
    /// client uses: it needs no permission to run queries. `body` is sent as
    /// CBOR unless `headers` give another `Content-Type` (JSON, or a string
    /// or bytes as they are), and the response body is read by its own:
    /// CBOR, JSON, text, or bytes otherwise. The endpoint writes structured
    /// bodies with its `api::res::body` middleware. Every status is returned
    /// rather than thrown, 404 for a path with no endpoint included, and a
    /// redirect is returned rather than followed. Throws
    /// `SurrealError.invalidQuery` without a namespace and database selected.
    public func api(
        _ path: String,
        method: SurrealAPIMethod = .get,
        body: SurrealValue? = nil,
        headers: [String: String] = [:],
        query: [String: String] = [:]
    ) async throws -> SurrealAPIResponse {
        try await scope.core.api(path, method: method, body: body, headers: headers, query: query, session: scope.session)
    }

    /// Runs a SurrealQL dump, such as one from `export()`, against the
    /// selected database over HTTP (`POST /import`). The dump must start
    /// with `OPTION IMPORT;`, as exports do. The import isn't transactional:
    /// if some statements fail, the rest still apply and this throws
    /// `SurrealError.importFailed` listing the failures. It runs as long as
    /// the dump takes: `requestTimeout` doesn't apply.
    public func `import`(_ sql: String) async throws {
        try await scope.core.importSQL(sql, session: scope.session)
    }

    /// Exports the selected database as SurrealQL over HTTP (`/export`).
    /// With no options, everything is exported. It runs as long as the dump
    /// takes: `requestTimeout` doesn't apply.
    public func export(_ options: SurrealExportOptions? = nil) async throws -> String {
        try await scope.core.export(options, session: scope.session)
    }

    /// Opens an interactive transaction: statements sent through the returned
    /// handle run inside it until you call `commit()` or `cancel()`.
    /// WebSocket only; throws `SurrealError.unsupportedFeature` over HTTP.
    public func beginTransaction() async throws -> SurrealInteractiveTransaction {
        let txn = try await scope.core.beginTransaction(session: scope.session)
        return SurrealInteractiveTransaction(core: scope.core, session: scope.session, id: txn)
    }

    /// Runs `body` in an interactive transaction, committing it if `body`
    /// returns and cancelling it if `body` throws.
    public func withTransaction<T: Sendable>(
        _ body: @Sendable (SurrealInteractiveTransaction) async throws -> T
    ) async throws -> T {
        try await scope.core.withTransaction(session: scope.session, body)
    }

    /// Opens a live query stream in this session. Throws
    /// `SurrealError.unsupportedFeature` when the client was created with an
    /// HTTP endpoint.
    ///
    /// The stream hands each event to one iterator: iterate it from one
    /// task, and pass the events on to anything else that needs them.
    public func live<T: Decodable & Sendable>(_ query: LiveQuery<T>) async throws -> AsyncStream<LiveEvent<T>> {
        try await scope.core.live(query, session: scope.session)
    }

    /// Attaches to a live query already running on this connection, such as
    /// one started with a raw `LIVE SELECT`, and streams its notifications,
    /// starting with any that arrived before this call. Unlike `live(_:)`,
    /// the stream finishes on a reconnect: the SDK doesn't know the query,
    /// so it can't re-issue it.
    public func liveOf<T: Decodable & Sendable>(_ queryID: UUID, as type: T.Type) async throws -> AsyncStream<LiveEvent<T>> {
        try await scope.core.liveOf(queryID, session: scope.session, as: type)
    }

    public func kill(liveQueryID: UUID) async throws {
        try await scope.core.kill(liveQueryID: liveQueryID, session: scope.session)
    }
}
