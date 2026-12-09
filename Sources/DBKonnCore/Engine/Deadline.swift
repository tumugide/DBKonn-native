import Foundation

/// Runs work against a deadline that holds even when the work ignores
/// cancellation.
///
/// A task group cannot do this: it waits for every child before returning,
/// so a NIO future stuck on a half-open socket keeps the "timeout" waiting
/// with it. Here the caller resumes the moment the deadline passes, the work
/// is cancelled and left to finish on its own, and `abandoned` receives
/// whatever it eventually produces, so a connection that completes late can
/// still be closed.
public enum Deadline {
    public static func run<T: Sendable>(
        _ limit: Duration,
        onTimeout timeoutError: @autoclosure @escaping @Sendable () -> any Error,
        abandoned: (@Sendable (T) async -> Void)? = nil,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                let work = Task {
                    do {
                        let value = try await body()
                        if !race.finish(.success(value)), let abandoned { await abandoned(value) }
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    guard !Task.isCancelled else { return }
                    if race.finish(.failure(timeoutError())) { work.cancel() }
                }
                race.onFinish { work.cancel(); timer.cancel() }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }
}

/// Resumes a continuation exactly once, from whichever side finishes first.
private final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var pending: Result<T, any Error>?
    private var done = false
    private var cleanup: (@Sendable () -> Void)?

    func install(_ continuation: CheckedContinuation<T, any Error>) {
        lock.lock()
        if let pending {
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func onFinish(_ body: @escaping @Sendable () -> Void) {
        lock.lock()
        if done {
            lock.unlock()
            body()
            return
        }
        cleanup = body
        lock.unlock()
    }

    /// `true` if this call won the race.
    @discardableResult
    func finish(_ result: Result<T, any Error>) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { pending = result }
        let cleanup = self.cleanup
        self.cleanup = nil
        lock.unlock()
        continuation?.resume(with: result)
        cleanup?()
        return true
    }
}
