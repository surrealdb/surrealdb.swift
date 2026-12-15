import Foundation

/// A transaction held open on the server, which statements join one call at
/// a time until ``commit()`` or ``cancel()``.
///
/// Unlike `transaction { tx in ... }`, which sends every statement in one
/// `BEGIN ... COMMIT` query, an interactive transaction lets you read
/// results and decide what to do next before committing. Nothing it writes
/// is visible to other sessions until it commits.
///
/// Open one with `beginTransaction()` or `withTransaction { tx in ... }` on a
/// client or session. WebSocket only: the server doesn't allow it over HTTP.
/// The transaction lives on the connection, so it's lost if the connection
/// drops; later calls on it throw.
public struct SurrealInteractiveTransaction: SurrealScoped {
    private let core: SurrealClientCore
    private let session: SessionID?

    /// The transaction's id on the server.
    public let id: UUID

    init(core: SurrealClientCore, session: SessionID?, id: UUID) {
        self.core = core
        self.session = session
        self.id = id
    }

    public var scope: SurrealScope {
        SurrealScope(core: core, session: session, txn: id)
    }

    /// Commits the transaction. Throws if the server can't, for example
    /// because of a conflicting write; the transaction is then gone.
    ///
    /// Throws `CancellationError` without committing if the task is already
    /// cancelled. Once the commit has started, cancelling the task no longer
    /// stops it: this waits for the server's answer.
    public func commit() async throws {
        try await core.commitTransaction(id, session: session)
    }

    /// Discards everything the transaction wrote.
    public func cancel() async throws {
        try await core.cancelTransaction(id, session: session)
    }
}

extension SurrealClientCore {
    func withTransaction<T: Sendable>(
        session: SessionID?,
        _ body: @Sendable (SurrealInteractiveTransaction) async throws -> T
    ) async throws -> T {
        let id = try await beginTransaction(session: session)
        let transaction = SurrealInteractiveTransaction(core: self, session: session, id: id)
        let result: T
        do {
            result = try await body(transaction)
        } catch {
            // If `body` threw because this task was cancelled, a cancel sent
            // from here would be refused before it left the client, leaving
            // the transaction open on the server. Send it from a task of its
            // own.
            await Task.detached { try? await transaction.cancel() }.value
            throw error
        }
        do {
            try await transaction.commit()
        } catch {
            // The commit may never have been sent (this task was cancelled
            // after `body` returned), so roll back the same way. A commit
            // that was sent finishes regardless, so this can't undo one.
            await Task.detached { try? await transaction.cancel() }.value
            throw error
        }
        return result
    }
}
