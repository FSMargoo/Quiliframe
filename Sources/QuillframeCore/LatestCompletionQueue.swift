import Foundation

/// A synchronous native call cannot be preempted. Keep at most one call in
/// flight and one pending closure (replacing it as the user types).
final class LatestCompletionQueue: @unchecked Sendable {
    private struct Job: Sendable {
        let id: UUID
        let operation: @Sendable () throws -> CompletionResponse
        let continuation: CheckedContinuation<CompletionResponse, Error>
    }

    private let queue = DispatchQueue(label: "app.quillframe.completion", qos: .userInitiated)
    private let lock = NSLock()
    // Protected by lock. `running` becomes nil when its caller is cancelled,
    // even though the native call might still be executing on the serial queue.
    private var running: Job?
    private var pending: Job?
    private var draining = false

    func submit(_ operation: @escaping @Sendable () throws -> CompletionResponse) async throws -> CompletionResponse {
        let id = UUID()
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(Job(id: id, operation: operation, continuation: continuation))
            }
        } onCancel: {
            self.cancel(id)
        }
        try Task.checkCancellation()
        return response
    }

    private func enqueue(_ job: Job) {
        lock.lock()
        // Check cancellation under the same lock as cancel(): an early onCancel
        // may not have found this job, but the task's cancellation bit is set.
        guard !Task.isCancelled else {
            lock.unlock()
            job.continuation.resume(throwing: CancellationError())
            return
        }
        let obsoleteRunning = running
        let obsoletePending = pending
        running = nil
        pending = job
        let start = !draining
        draining = true
        lock.unlock()
        obsoleteRunning?.continuation.resume(throwing: CancellationError())
        obsoletePending?.continuation.resume(throwing: CancellationError())
        if start { queue.async { self.drain() } }
    }

    private func cancel(_ id: UUID) {
        let cancelled = lock.withLock { () -> Job? in
            if pending?.id == id {
                defer { pending = nil }
                return pending
            }
            if running?.id == id {
                defer { running = nil }
                return running
            }
            return nil
        }
        cancelled?.continuation.resume(throwing: CancellationError())
    }

    private func takeNext() -> Job? {
        lock.withLock {
            guard let job = pending else {
                draining = false
                return nil
            }
            pending = nil
            running = job
            return job
        }
    }

    private func drain() {
        while let job = takeNext() {
            let result = Result { try job.operation() }
            let done = lock.withLock { () -> Job? in
                guard running?.id == job.id else { return nil }
                defer { running = nil }
                return running
            }
            done?.continuation.resume(with: result)
        }
    }
}
