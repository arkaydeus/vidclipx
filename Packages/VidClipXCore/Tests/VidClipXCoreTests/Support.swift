import Foundation
import Synchronization
@testable import VidClipXCore

/// Serves downloads from local files and `data(from:)` from a dictionary.
final class LocalFetcher: FileFetcher {
    private let files: [URL: URL]
    private let dataByURL: [URL: Data]
    private let downloads = Mutex<[URL]>([])

    init(files: [URL: URL] = [:], data: [URL: Data] = [:]) {
        self.files = files
        self.dataByURL = data
    }

    var downloadedURLs: [URL] { downloads.withLock { $0 } }

    func download(from url: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        downloads.withLock { $0.append(url) }
        guard let source = files[url] else { throw FileFetcherError.httpStatus(404, url) }
        // Give concurrent callers a chance to overlap.
        try await Task.sleep(for: .milliseconds(50))
        let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? 0
        try FileManager.default.copyItem(at: source, to: destination)
        progress(size, size)
    }

    func data(from url: URL) async throws -> Data {
        guard let data = dataByURL[url] else { throw FileFetcherError.httpStatus(404, url) }
        return data
    }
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
