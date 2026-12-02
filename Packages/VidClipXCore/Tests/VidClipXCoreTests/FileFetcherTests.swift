import Foundation
import Network
import Synchronization
import Testing
@testable import VidClipXCore

@Suite struct FileFetcherTests {
    @Test func cancellationBeforeRegistrationSkipsTaskCreation() async throws {
        let directory = try TemporaryDirectory()
        let delegate = DownloadDelegate(destination: directory.url.appending(path: "download"), progress: { _, _ in })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        delegate.cancel()

        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.start(continuation: continuation) {
                    Issue.record("A cancelled download created a URLSession task")
                    return session.downloadTask(with: directory.url)
                }
            }
        }
    }

    @Test func preCancelledDownloadNeverContactsServer() async throws {
        let directory = try TemporaryDirectory()
        let server = try LoopbackHTTPServer(body: Data("payload".utf8))
        let url = try await server.start()
        let destination = directory.url.appending(path: "download")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await URLSessionFileFetcher().download(from: url, to: destination) { _, _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(server.requests == 0)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func cancelsInProgressDownloadBeforeDestinationIsWritten() async throws {
        let directory = try TemporaryDirectory()
        let server = try LoopbackHTTPServer(body: Data(repeating: 32, count: 64 * 1024), holdOpen: true)
        let url = try await server.start()
        let destination = directory.url.appending(path: "download")
        let downloaded = Mutex<Int64>(0)
        let task = Task {
            try await URLSessionFileFetcher().download(from: url, to: destination) { bytes, _ in
                downloaded.withLock { $0 = bytes }
            }
        }
        defer { task.cancel() }
        try await #require(eventually { downloaded.withLock { $0 } > 0 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func rejectsNonSuccessHTTPResponse() async throws {
        let directory = try TemporaryDirectory()
        let server = try LoopbackHTTPServer(status: "503 Service Unavailable", body: Data("try later".utf8))
        let url = try await server.start()
        let destination = directory.url.appending(path: "download")
        await #expect(throws: FileFetcherError.httpStatus(503, url)) {
            try await URLSessionFileFetcher().download(from: url, to: destination) { _, _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func propagatesDestinationMoveFailure() async throws {
        let directory = try TemporaryDirectory()
        let server = try LoopbackHTTPServer(body: Data("downloaded".utf8))
        let url = try await server.start()
        let destination = directory.url.appending(path: "existing")
        let original = Data("original".utf8)
        try original.write(to: destination)
        await #expect(throws: CocoaError.self) {
            try await URLSessionFileFetcher().download(from: url, to: destination) { _, _ in }
        }
        #expect(try Data(contentsOf: destination) == original)
        #expect(server.requests == 1)
    }
}

private final class LoopbackHTTPServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "VidClipX.Tests.HTTP")
    private let response: Data
    private let holdOpen: Bool
    private let connections = Mutex<[NWConnection]>([])
    private let requestCount = Mutex(0)

    var requests: Int { requestCount.withLock { $0 } }

    init(status: String = "200 OK", body: Data, holdOpen: Bool = false) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.holdOpen = holdOpen
        let length = holdOpen ? body.count * 10 : body.count
        response = Data("HTTP/1.1 \(status)\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n".utf8) + body
    }

    func start() async throws -> URL {
        let (ports, readiness) = AsyncThrowingStream<NWEndpoint.Port, any Error>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port {
                    readiness.yield(port)
                    readiness.finish()
                }
            case let .failed(error), let .waiting(error):
                readiness.finish(throwing: error)
            case .cancelled:
                readiness.finish()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.respond(on: $0) }
        listener.start(queue: queue)
        var iterator = ports.makeAsyncIterator()
        let port = try #require(try await iterator.next())
        return URL(string: "http://127.0.0.1:\(port.rawValue)/download")!
    }

    private func respond(on connection: NWConnection) {
        connections.withLock { $0.append(connection) }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self, data?.isEmpty == false else {
                connection.cancel()
                return
            }
            requestCount.withLock { $0 += 1 }
            connection.send(content: response, completion: .contentProcessed { [holdOpen] _ in
                if !holdOpen { connection.cancel() }
            })
        }
    }

    deinit {
        listener.cancel()
        for connection in connections.withLock({ $0 }) { connection.cancel() }
    }
}
