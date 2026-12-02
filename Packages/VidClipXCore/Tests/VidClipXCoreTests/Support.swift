import Foundation
import Synchronization
@testable import VidClipXCore

/// Serves downloads from local files and `data(from:)` from a dictionary.
final class LocalFetcher: FileFetcher {
    private let files: [URL: URL]
    private let dataByURL: [URL: Data]
    private let downloads = Mutex<[URL]>([])
    private let beforeCopy: @Sendable (URL, @Sendable (Int64, Int64?) -> Void) async throws -> Void

    init(
        files: [URL: URL] = [:], data: [URL: Data] = [:],
        beforeCopy: @escaping @Sendable (URL, @Sendable (Int64, Int64?) -> Void) async throws -> Void = { _, _ in
            try await Task.sleep(for: .milliseconds(50))
        }
    ) {
        self.files = files
        self.dataByURL = data
        self.beforeCopy = beforeCopy
    }

    var downloadedURLs: [URL] { downloads.withLock { $0 } }

    func download(from url: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        downloads.withLock { $0.append(url) }
        try await beforeCopy(url, progress)
        guard let source = files[url] else { throw FileFetcherError.httpStatus(404, url) }
        let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? 0
        try FileManager.default.copyItem(at: source, to: destination)
        progress(size, size)
    }

    func data(from url: URL) async throws -> Data {
        guard let data = dataByURL[url] else { throw FileFetcherError.httpStatus(404, url) }
        return data
    }
}

func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while clock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return try await condition()
}

/// A temporary directory removed when the value is deinitialised.
final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "vidclipx-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
