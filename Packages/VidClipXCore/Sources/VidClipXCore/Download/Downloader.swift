import Darwin
import Foundation
import Synchronization

/// What to download and where.
public struct DownloadRequest: Sendable, Hashable {
    public var url: URL
    /// yt-dlp's id for the video (from the metadata); output files carry it as `[<id>]`.
    public var videoID: String
    public var title: String?
    public var formatSelector: String
    public var extractAudio: Bool
    public var libraryFolder: URL

    public init(
        url: URL, videoID: String, title: String? = nil, formatSelector: String,
        extractAudio: Bool = false, libraryFolder: URL
    ) {
        self.url = url
        self.videoID = videoID
        self.title = title
        self.extractAudio = extractAudio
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
        try await run(YtDlpArguments.metadata(url: url, tools: tools)) {
            if case let .stdout(line) = $0 { stdout.append(line) }
        }
        return try VideoMetadata.decode(Data(stdout.joined(separator: "\n").utf8))
    }

    /// Publishes the finished media and sidecars only after yt-dlp exits successfully.
    public func download(
        _ request: DownloadRequest,
        progress: (DownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        let library = request.libraryFolder
        let partialRoot = library.appending(path: Self.partialFolderName, directoryHint: .isDirectory)
        let job = partialRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let lease: Int32
        do {
            try fm.createDirectory(at: library, withIntermediateDirectories: true)
            let libraryLock = try Self.lockDirectory(library.resolvingSymlinksInPath(), operation: LOCK_EX)
            defer { close(libraryLock) }
            try fm.createDirectory(at: partialRoot, withIntermediateDirectories: true)
            guard try partialRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isRealDirectory else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                lease = try Self.lockDirectory(job, operation: LOCK_EX | LOCK_NB)
            } catch {
                try? fm.removeItem(at: job)
                throw error
            }
        } catch {
            throw DownloadError.libraryUnavailable(path: library.path, message: error.localizedDescription)
        }
        defer {
            try? fm.removeItem(at: job)
            close(lease)
            if let libraryLock = try? Self.lockDirectory(library.resolvingSymlinksInPath(), operation: LOCK_EX) {
                _ = rmdir(partialRoot.path)
                close(libraryLock)
            }
        }

        progress(.starting)
        var reportedPath: String?
        let arguments = YtDlpArguments.download(
            url: request.url, formatSelector: request.formatSelector,
            extractAudio: request.extractAudio, tools: tools
        )
        try await run(arguments, currentDirectory: job) { output in
            switch output {
            case let .stdout(line):
                switch YtDlpOutput.parse(line) {
                case let .progress(update)?: progress(update)
                case let .finishedFile(path)?: reportedPath = path
                case nil: break
                }
            case let .stderr(line):
                if case let .progress(update)? = YtDlpOutput.parse(line) { progress(update) }
            }
        }

        guard let reportedPath, let media = Self.stagedMedia(at: reportedPath, in: job) else {
            throw DownloadError.outputNotFound
        }
        do {
            return try Self.publish(media, from: job, for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DownloadError.libraryUnavailable(path: library.path, message: error.localizedDescription)
        }
    }

    /// Removes abandoned UUID job directories. Active jobs hold an exclusive lease.
    /// The age threshold also protects recent jobs left by older versions or an abrupt quit.
    public static func removeStaleDownloads(in library: URL, now: Date = .now) {
        let fm = FileManager.default
        let root = library.appending(path: partialFolderName, directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let libraryLock = try? lockDirectory(library.resolvingSymlinksInPath(), operation: LOCK_EX) else { return }
        defer { close(libraryLock) }
        guard (try? root.resourceValues(forKeys: keys).isRealDirectory) == true,
              let jobs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        else { return }

        for job in jobs {
            guard UUID(uuidString: job.lastPathComponent) != nil,
                  let values = try? job.resourceValues(forKeys: keys), values.isRealDirectory,
                  let modified = values.contentModificationDate, now.timeIntervalSince(modified) >= 86_400,
                  let lease = try? lockDirectory(job, operation: LOCK_EX | LOCK_NB)
            else { continue }
            try? fm.removeItem(at: job)
            close(lease)
        }
        _ = rmdir(root.path)
    }

    private static func lockDirectory(_ directory: URL, operation: Int32) throws -> Int32 {
        // For the selected library itself, the caller explicitly resolves any user-chosen symlink.
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, operation) != 0 {
            if errno == EINTR { continue }
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        return fd
    }

    private static func stagedMedia(at path: String, in job: URL) -> URL? {
        let url = URL(fileURLWithPath: path, relativeTo: job).absoluteURL
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().path == job.resolvingSymlinksInPath().path,
              url.deletingPathExtension().lastPathComponent == "media",
              url.pathExtension.wholeMatch(of: /[A-Za-z0-9]{1,16}/) != nil,
              isRegularFile(url)
        else { return nil }
        return url
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    private static func publish(_ media: URL, from job: URL, for request: DownloadRequest) throws -> URL {
        let fm = FileManager.default
        let library = request.libraryFolder
        let ext = media.pathExtension
        let info = job.appending(path: "media.info.json")
        let metadata = isRegularFile(info) ? (try? Data(contentsOf: info)).flatMap { try? VideoMetadata.decode($0) } : nil
        let title = cleanName(request.title ?? metadata?.title ?? "Untitled")
        let id = cleanName(request.videoID, replacingBrackets: true)
        let identifier = id.isEmpty || id != request.videoID || id.utf8.count > 42
            ? "\(prefix(id, bytes: 25))-\(Checksum.sha256(of: Data(request.videoID.utf8)).prefix(16))"
            : id
        let sidecars = (["info.json"] + LibraryScanner.thumbnailExtensions)
            .map { (job.appending(path: "media." + $0), $0) }
            .filter { isRegularFile($0.0) }
        let outputs = sidecars + [(media, ext)]
        let volumeLimit = pathconf(library.path, _PC_NAME_MAX)
        let limit = volumeLimit > 0 ? min(Int(volumeLimit), 255) : 255
        let lease = try lockDirectory(library.resolvingSymlinksInPath(), operation: LOCK_EX)
        defer { close(lease) }
        let longestExtension = outputs.map { $0.1.utf8.count }.max() ?? 0
        let names = try fm.contentsOfDirectory(atPath: library.path)
        var occupied = Set(names.map { name in
            let stem = name.hasSuffix(".info.json") ? String(name.dropLast(".info.json".count))
                : (name as NSString).deletingPathExtension
            return stem.lowercased()
        })

        var copy = 1
        while true {
            try Task.checkCancellation()
            let suffix = copy == 1 ? " [\(identifier)]" : " (\(copy)) [\(identifier)]"
            let budget = min(200, limit - suffix.utf8.count - 1 - longestExtension)
            guard budget > 0 else { throw CocoaError(.fileWriteInvalidFileName) }
            let shortenedTitle = prefix(title, bytes: budget)
            let stem = (shortenedTitle.isEmpty ? prefix("Untitled", bytes: budget) : shortenedTitle) + suffix
            var published: [URL] = []
            do {
                if occupied.contains(stem.lowercased()) { throw POSIXError(.EEXIST) }
                for (source, outputExtension) in outputs {
                    let target = library.appending(path: stem + "." + outputExtension)
                    guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    published.append(target)
                }
                // Publishing the media last makes the completed set visible to library scans.
                return published[published.count - 1]
            } catch {
                for (target, output) in zip(published, outputs).reversed() {
                    try fm.moveItem(at: target, to: output.0)
                }
                guard (error as? POSIXError)?.code == .EEXIST else { throw error }
                occupied.insert(stem.lowercased())
                copy += 1
            }
        }
    }

    private static func cleanName(_ text: String, replacingBrackets: Bool = false) -> String {
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: replacingBrackets ? "/:[]" : "/:"))
        let sanitized = text.components(separatedBy: invalid).joined(separator: "_")
        return sanitized.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            .decomposedStringWithCanonicalMapping
    }

    private static func prefix(_ text: String, bytes: Int) -> String {
        var result = ""
        var remaining = bytes
        for character in text {
            remaining -= String(character).utf8.count
            if remaining < 0 { break }
            result.append(character)
        }
        return result
    }

    /// Streams diagnostics and retains their original bytes for failures.
    private func run(
        _ arguments: [String], currentDirectory: URL? = nil, onOutput: (ProcessOutput) -> Void
    ) async throws {
        try Task.checkCancellation()
        let exited = ExitSignal()
        let command = Command(tools.ytDlp, arguments, environment: environment, currentDirectory: currentDirectory)
        let stderr = Mutex(Data())
        do {
            let stream = ProcessRunner.stream(command, gracePeriod: gracePeriod, onExit: { exited.fire() }) { bytes in
                stderr.withLock { $0.append(bytes) }
            }
            for try await output in stream { onOutput(output) }
        } catch let error as ProcessRunnerError {
            await exited.wait()
            try Task.checkCancellation()
            let description: String
            switch error {
            case let .nonZeroExit(code, _): description = "yt-dlp exited with code \(code)."
            case let .killedBySignal(signal, _): description = "yt-dlp was stopped by signal \(signal)."
            default: throw error
            }
            throw DownloadError.ytDlpFailed(YtDlpFailure(
                stderr: stderr.withLock { String(decoding: $0, as: UTF8.self) }, exitDescription: description
            ))
        }
        await exited.wait()
        try Task.checkCancellation()
    }
}

private extension URLResourceValues {
    var isRealDirectory: Bool { isDirectory == true && isSymbolicLink == false }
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
