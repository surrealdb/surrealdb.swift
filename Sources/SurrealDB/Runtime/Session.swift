import Foundation

/// A logical session multiplexed over the same physical connection as the
/// `SurrealClient` it was created from. Each session has its own namespace/
/// database selection, authentication state, and bound variables, independent
/// of the client's default session and any other forked sessions.
///
/// Create one via `SurrealClient.newSession()` (blank) or `forkSession()`
/// (clones the current namespace, database, authentication, and variables).
/// Only available on WebSocket endpoints — `SurrealClient.newSession()` and
/// `forkSession()` throw `SurrealError.unsupportedFeature` on HTTP.
///
/// Not to be confused with `SessionContext`, the static namespace/database/
/// token snapshot passed to `SurrealClient.init(session:)` to resume a login —
/// that's local, one-shot configuration with no server-side identity, whereas
/// a `SurrealSession` is live, forkable, closeable, and tracked by the server
/// under its own `SessionID`.
public struct SurrealSession: SurrealLiveQueryable, SurrealSessionScoped {
    private let core: SurrealClientCore

    /// This session's identifier, as attached on the server.
    public let id: SessionID

    init(core: SurrealClientCore, id: SessionID) {
        self.core = core
        self.id = id
    }

    public var scope: SurrealScope {
        SurrealScope(core: core, session: id, txn: nil)
    }

    /// Whether this session is still attached to the connection. Becomes
    /// `false` after `closeSession()`.
    public var isValid: Bool {
        get async { await core.hasSession(id) }
    }

    /// Creates a new session by cloning this session's namespace, database,
    /// authentication, and variables. The clone is independent afterwards —
    /// later changes on either session do not affect the other.
    public func forkSession() async throws -> SurrealSession {
        let newID = try await core.createSession(cloneFrom: id)
        return SurrealSession(core: core, id: newID)
    }

    /// Destroys this session on the server. Using the session afterwards
    /// throws `SurrealError.invalidSession`.
    public func closeSession() async throws {
        try await core.destroySession(id)
    }

    /// Runs `body` with this session and always closes it afterwards, even if
    /// `body` throws.
    public func withSession<T: Sendable>(
        _ body: @Sendable (SurrealSession) async throws -> T
    ) async throws -> T {
        do {
            let result = try await body(self)
            try await closeSession()
            return result
        } catch {
            try? await closeSession()
            throw error
        }
    }
}
