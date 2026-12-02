import Foundation
import Synchronization

/// Downloads files. Abstracted so the tool manager can be tested without the network.
public protocol FileFetcher: Sendable {
    /// Downloads `url` to `destination` (which must not exist), reporting
    /// `(bytesWritten, expectedBytes)` as it goes.
    func download(
        from url: URL,
        to destination: URL,
        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws

    /// Fetches a small resource into memory (e.g. a checksum list).
    func data(from url: URL) async throws -> Data
}

public enum FileFetcherError: Error, Sendable, Hashable, CustomStringConvertible {
    case httpStatus(Int, URL)

    public var description: String {
        switch self {
        case let .httpStatus(code, url): "Download failed with HTTP \(code): \(url.absoluteString)"
        }
    }
}

public struct URLSessionFileFetcher: FileFetcher {
    public init() {}

    public func download(
        from url: URL,
        to destination: URL,
        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        let delegate = DownloadDelegate(destination: destination, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.start(continuation: continuation) { session.downloadTask(with: url) }
            }
        } onCancel: {
            delegate.cancel()
        }
        try Task.checkCancellation()
    }

    public func data(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FileFetcherError.httpStatus(http.statusCode, url)
        }
        return data
    }
}

final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private struct State {
        var task: URLSessionDownloadTask?
        var continuation: CheckedContinuation<Void, any Error>?
        var cancelled = false
        var failure: (any Error)?
    }

    private let destination: URL
    private let progress: @Sendable (Int64, Int64?) -> Void
    private let state = Mutex(State())

    init(destination: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    func start(
        continuation: CheckedContinuation<Void, any Error>, makeTask: () -> URLSessionDownloadTask
    ) {
        let task = state.withLock { state -> URLSessionDownloadTask? in
            guard !state.cancelled else { return nil }
            let task = makeTask()
            state.task = task
            state.continuation = continuation
            return task
        }
        if let task {
            task.resume()
        } else {
            continuation.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        let task = state.withLock { state in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
    }

    private func finish(with error: (any Error)?) {
        let continuation = state.withLock { state in
            defer {
                state.continuation = nil
                state.task = nil
            }
            return state.continuation
        }
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        let expected = totalBytesExpectedToWrite == NSURLSessionTransferSizeUnknown ? nil : totalBytesExpectedToWrite
        progress(totalBytesWritten, expected)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this method returns, so move it now.
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw FileFetcherError.httpStatus(http.statusCode, downloadTask.originalRequest?.url ?? destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            state.withLock { $0.failure = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (failure, cancelled) = state.withLock { ($0.failure, $0.cancelled) }
        if cancelled {
            finish(with: CancellationError())
        } else {
            finish(with: error ?? failure)
        }
    }
}
