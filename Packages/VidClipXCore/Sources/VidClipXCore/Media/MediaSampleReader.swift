import Dispatch
import Synchronization

/// AVAssetReader synchronously waits for data. Keep those waits off Swift's cooperative pool,
/// where other tasks may need to run before the reader can finish.
enum MediaSampleReader {
    static func run<T: Sendable>(
        _ read: @escaping @Sendable (_ checkCancellation: () throws -> Void) throws -> T
    ) async throws -> T {
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        func checkCancellation() throws {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                        try checkCancellation()
                        return try read(checkCancellation)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}
