import Foundation

/// Runs `operation`, throwing `SurrealError.timeout` if it hasn't finished
/// within `seconds`, and `CancellationError` as soon as the caller is
/// cancelled. In both cases the operation is cancelled but not waited for:
/// some URLSession calls ignore cancellation, and a task group would block
/// until they returned.
func withTimeout<T: Sendable>(
    seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = Race<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.start(continuation)
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            race.add(work)
            if seconds > 0, seconds.isFinite {
                // Raced too, so a long timeout doesn't leave its timer
                // sleeping after the operation has finished.
                race.add(Task {
                    try? await Task.sleep(nanoseconds: seconds.sleepNanoseconds)
                    guard !Task.isCancelled else { return }
                    race.finish(.failure(SurrealError.timeout))
                })
            }
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

extension TimeInterval {
    /// This many seconds as nanoseconds for `Task.sleep`. An interval longer
    /// than about 31 years, infinity included, is cut to that: nothing
    /// outlives it, and converting such an interval directly would trap.
    /// Zero, a negative interval and NaN are no sleep at all.
    var sleepNanoseconds: UInt64 {
        guard self > 0 else { return 0 }
        return UInt64(Swift.min(self, 1_000_000_000) * 1_000_000_000)
    }
}

/// Resumes a continuation with whichever result arrives first, and cancels
/// the tasks still racing.
private final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var done = false

    func start(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            // Cancelled before the continuation existed.
            done = true
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func add(_ task: Task<Void, Never>) {
        lock.lock()
        let cancelNow = done
        if !done { tasks.append(task) }
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        guard let continuation else {
            if pending == nil { pending = result }
            lock.unlock()
            return
        }
        done = true
        self.continuation = nil
        let tasks = self.tasks
        self.tasks = []
        lock.unlock()

        for task in tasks {
            task.cancel()
        }
        continuation.resume(with: result)
    }
}
