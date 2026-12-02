import Foundation
import Synchronization

/// What to download and where.
public struct DownloadRequest: Sendable, Hashable {
    public var url: URL
    /// yt-dlp's id for the video (from the metadata); output files carry it as `[<id>]`.
    public var videoID: String
    public var formatSelector: String
    public var libraryFolder: URL

    public init(url: URL, videoID: String, formatSelector: String, libraryFolder: URL) {
        self.url = url
        self.videoID = videoID
        self.formatSelector = formatSelector
        self.libraryFolder = libraryFolder
    }
}

/// A failed yt-dlp run, with everything it wrote to stderr.
public struct YtDlpFailure: Sendable, Hashable {
    /// yt-dlp's stderr, verbatim.
    public var stderr: String
    /// e.g. "yt-dlp exited with code 1".
    public var exitDescription: String

    public init(stderr: String, exitDescription: String) {
        self.stderr = stderr
        self.exitDescription = exitDescription
    }

    public var looksLikeExtractorBreakage: Bool { YtDlpErrorClassifier.looksLikeExtractorBreakage(stderr) }
}

public enum DownloadError: Error, Sendable, Hashable, CustomStringConvertible {
    case ytDlpFailed(YtDlpFailure)
    case libraryUnavailable(path: String, message: String)
    case outputNotFound

    public var description: String {
        switch self {
        case let .ytDlpFailed(failure):
            failure.stderr.isEmpty ? failure.exitDescription : failure.stderr
        case let .libraryUnavailable(path, message):
            "The library folder \(path) can't be used: \(message)"
        case .outputNotFound:
            "yt-dlp finished, but the downloaded file could not be found in the library folder."
        }
    }
}

/// Fetches metadata and downloads videos with the managed yt-dlp.
public struct Downloader: Sendable {
    /// Name of the hidden folder inside the library that holds in-progress downloads.
    public static let partialFolderName = ".vidclipx-partial"
    /// Keeps memory bounded if yt-dlp is unusually chatty; the error shows the newest lines.
    static let stderrLineLimit = 5_000

    public var tools: YtDlpTools
    public var gracePeriod: Duration
    /// `nil` inherits VidClipX's environment.
    public var environment: [String: String]?

    public init(tools: YtDlpTools, gracePeriod: Duration = ProcessRunner.defaultGracePeriod, environment: [String: String]? = nil) {
        self.tools = tools
        self.gracePeriod = gracePeriod
        self.environment = environment
    }

    /// Runs `yt-dlp -J` for one video.
    public func fetchMetadata(for url: URL) async throws -> VideoMetadata {
        var stdout: [String] = []
        try await run(YtDlpArguments.metadata(url: url, tools: tools)) { stdout.append($0) }
        return try VideoMetadata.decode(Data(stdout.joined(separator: "\n").utf8))
    }

    /// Downloads into the library folder and returns the final media file.
    ///
    /// Partial files live in a private folder inside the library until yt-dlp moves the
    /// finished file into place. On cancellation or failure, the process is stopped
    /// (SIGTERM, then SIGKILL after the grace period), and once it has exited every file
    /// this download created is removed before the error is rethrown.
    public func download(
        _ request: DownloadRequest,
        progress: (DownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        let fm = FileManager.default
        let library = request.libraryFolder
        let partialRoot = library.appending(path: Self.partialFolderName, directoryHint: .isDirectory)
        let temp = partialRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        } catch {
            throw DownloadError.libraryUnavailable(path: library.path, message: error.localizedDescription)
        }
        let marker = "[\(request.videoID)]"
        let existing = Self.files(in: library, containing: marker)
        defer {
            try? fm.removeItem(at: temp)
            // Only removes the parent when no other download is using it.
            try? fm.removeItem(at: partialRoot, onlyIfEmpty: true)
        }

        progress(.starting)
        var reportedPath: String?
        do {
            let arguments = YtDlpArguments.download(
                url: request.url, formatSelector: request.formatSelector,
                libraryFolder: library, tempFolder: temp, tools: tools
            )
            try await run(arguments) { line in
                switch YtDlpOutput.parse(line) {
                case let .progress(update)?: progress(update)
                case let .finishedFile(path)?: reportedPath = path
                case nil: break
                }
            }
        } catch {
            for name in Self.files(in: library, containing: marker).subtracting(existing) {
                try? fm.removeItem(at: library.appending(path: name))
            }
            throw error
        }

        if let reportedPath, fm.fileExists(atPath: reportedPath) {
            return URL(filePath: reportedPath)
        }
        guard let found = Self.newestMedia(in: library, containing: marker) else { throw DownloadError.outputNotFound }
        return found
    }

    // MARK: Internals

    /// Runs yt-dlp, passing stdout lines to `onStdout`. Throws `DownloadError.ytDlpFailed` with
    /// the full stderr on a non-zero exit, and `CancellationError` when cancelled. Either way it
    /// returns only after the process has exited.
    private func run(_ arguments: [String], onStdout: (String) -> Void) async throws {
        let exited = ExitSignal()
        let command = Command(tools.ytDlp, arguments, environment: environment)
        var stderr: [String] = []
        do {
            for try await output in ProcessRunner.stream(command, gracePeriod: gracePeriod, onExit: { exited.fire() }) {
                switch output {
                case let .stdout(line):
                    onStdout(line)
                case let .stderr(line):
                    stderr.append(line)
                    if stderr.count > Self.stderrLineLimit { stderr.removeFirst(stderr.count - Self.stderrLineLimit) }
                }
            }
        } catch let error as ProcessRunnerError {
            await exited.wait()
            if Task.isCancelled { throw CancellationError() }
            switch error {
            case let .nonZeroExit(code, _):
                throw DownloadError.ytDlpFailed(YtDlpFailure(
                    stderr: stderr.joined(separator: "\n"), exitDescription: "yt-dlp exited with code \(code)."
                ))
            case let .killedBySignal(signal, _):
                throw DownloadError.ytDlpFailed(YtDlpFailure(
                    stderr: stderr.joined(separator: "\n"), exitDescription: "yt-dlp was stopped by signal \(signal)."
                ))
            default:
                throw error
            }
        }
        // A cancelled consumer ends the stream early without an error.
        if Task.isCancelled {
            await exited.wait()
            throw CancellationError()
        }
    }

    static func files(in folder: URL, containing marker: String) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.filter { $0.contains(marker) })
    }

    static func newestMedia(in folder: URL, containing marker: String) -> URL? {
        files(in: folder, containing: marker)
            .map { folder.appending(path: $0) }
            .filter { LibraryScanner.mediaExtensions.contains($0.pathExtension.lowercased()) }
            .max { modificationDate($0) < modificationDate($1) }
    }

    private static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

/// Signals that a process has exited; waiters resume once, even after cancellation.
final class ExitSignal: Sendable {
    private struct State {
        var fired = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

private extension FileManager {
    func removeItem(at url: URL, onlyIfEmpty: Bool) throws {
        guard onlyIfEmpty else { return try removeItem(at: url) }
        // rmdir fails on a non-empty directory, which is exactly what we want.
        guard rmdir(url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
