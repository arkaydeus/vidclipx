import Darwin
import Foundation

/// How far an export has got.
public struct ExportProgress: Sendable, Hashable {
    /// 0…1 of the clip's duration, or nil before ffmpeg reports a time.
    public var fraction: Double?
    /// Encoding speed as a multiple of real time.
    public var speed: Double?
    /// Seconds of encoding left at the current speed.
    public var secondsRemaining: Double?

    /// What the export is doing.
    public var stage: Stage

    public enum Stage: Sendable, Hashable {
        /// Encoding, copying and joining.
        case exporting
        /// Decoding the passthrough result with ffprobe to check it.
        case validating
    }

    public init(fraction: Double? = nil, speed: Double? = nil, secondsRemaining: Double? = nil, stage: Stage = .exporting) {
        self.fraction = fraction
        self.speed = speed
        self.secondsRemaining = secondsRemaining
        self.stage = stage
    }

    public static let starting = ExportProgress()
}

/// Runs exports (spec §4.7, §5, §6): plans the ffmpeg arguments, runs the managed ffmpeg, reports
/// progress from `-progress pipe:1`, and publishes the result. Passthrough exports run several
/// ffmpeg steps and are checked with ffprobe before publication.
///
/// ffmpeg writes into a private staging directory beside the destination. Publication starts
/// after ffmpeg succeeds. Cancelling the task stops ffmpeg (SIGTERM, then SIGKILL) and removes
/// the staged output once the process has exited.
public struct ExportEngine: Sendable {
    /// The file version observed when choosing a destination.
    public struct Destination: Sendable, Hashable {
        public let url: URL
        fileprivate let state: DestinationState

        public init(_ url: URL) {
            self.url = url.standardizedFileURL
            state = DestinationState(at: self.url)
        }
    }

    public struct Job: Sendable, Hashable {
        public var source: ExportSource
        public var edit: EditModel
        public var options: ExportOptions
        public var destination: URL { approval.url }
        fileprivate let approval: Destination

        public init(source: ExportSource, edit: EditModel, options: ExportOptions, destination: URL) {
            self.init(source: source, edit: edit, options: options, approval: Destination(destination))
        }

        public init(source: ExportSource, edit: EditModel, options: ExportOptions, approval: Destination) {
            self.source = source
            self.edit = edit
            self.options = options
            self.approval = approval
        }
    }

    public var ffmpeg: URL
    /// Passthrough needs ffprobe to plan and validate; re-encode exports don't use it.
    public var ffprobe: URL?

    public init(ffmpeg: URL, ffprobe: URL? = nil) {
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
    }

    /// Exports `job` and returns the published file (the destination).
    public func run(_ job: Job, progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }) async throws -> URL {
        try await run(job, stagingCreated: nil, progress: progress)
    }

    func run(
        _ job: Job, stagingCreated: (@Sendable (URL) async throws -> Void)?,
        progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }
    ) async throws -> URL {
        try Task.checkCancellation()
        let destination = job.destination
        try Self.checkSource(job)
        guard job.approval.state != .unavailable else {
            throw ExportError.cannotSave(path: destination.path, reason: "The destination cannot be opened as a regular file.")
        }
        guard DestinationState(at: destination) == job.approval.state else {
            throw ExportError.destinationChanged(path: destination.path)
        }
        let folder = destination.deletingLastPathComponent()
        let staging = Self.stagingURL(for: destination)
        let directory = staging.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            Self.removeAbandonedExports(in: folder)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ExportError.cannotCreateFolder(path: directory.path, reason: error.localizedDescription)
        }

        do {
            try await stagingCreated?(directory)
        } catch {
            _ = rmdir(directory.path)
            throw error
        }
        let lock = Self.lockDirectory(directory)
        guard lock >= 0 else { throw Self.saveError(destination) }
        let work = directory.appending(path: Self.workFolder, directoryHint: .isDirectory)
        defer {
            _ = unlink(staging.path)
            try? FileManager.default.removeItem(at: work)
            _ = rmdir(directory.path)
            close(lock)
        }
        if job.options.mode == .passthrough {
            try await runPassthrough(job, output: staging, work: work, progress: progress)
        } else {
            let plan = try ExportPlanner.plan(source: job.source, edit: job.edit, options: job.options, output: staging)
            progress(.starting)
            try await runFFmpeg(plan.arguments, duration: plan.duration) { fraction, speed in
                var remaining: Double?
                if let speed, speed > 0 { remaining = max(0, plan.duration.seconds * (1 - fraction)) / speed }
                progress(ExportProgress(fraction: min(0.99, fraction), speed: speed, secondsRemaining: remaining))
            }
        }
        try Task.checkCancellation()
        try Self.checkSource(job)
        try Self.publish(staging, for: job)
        progress(ExportProgress(fraction: 1, secondsRemaining: 0))
        return destination
    }

    /// A short, private staging path on the same volume as the destination.
    public static func stagingURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appending(path: stagingPrefix + UUID().uuidString + stagingSuffix, directoryHint: .isDirectory)
            .appending(path: stagingFile)
    }

    private static let stagingPrefix = ".vidclipx-"
    private static let stagingSuffix = ".vidclipx-partial"
    private static let stagingFile = "output"
    /// Passthrough's intermediate segments, beside the staged output.
    private static let workFolder = "work"

    private static func lockDirectory(_ directory: URL) -> Int32 {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return -1 }
        var locked = stat()
        var current = stat()
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0, fstat(descriptor, &locked) == 0,
              lstat(directory.path, &current) == 0,
              locked.st_dev == current.st_dev, locked.st_ino == current.st_ino,
              locked.st_uid == geteuid() else {
            close(descriptor)
            return -1
        }
        return descriptor
    }

    static func removeAbandonedExports(in folder: URL, lockDirectory: (URL) -> Int32 = Self.lockDirectory) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(stagingPrefix) && name.hasSuffix(stagingSuffix) {
            let token = name.dropFirst(stagingPrefix.count).dropLast(stagingSuffix.count)
            guard UUID(uuidString: String(token)) != nil else { continue }
            let directory = folder.appending(path: name, directoryHint: .isDirectory)
            // No files exist until the creator has the lock. Skip fresh empty directories
            // before flock so cleanup cannot contend with their initial lock attempt.
            var metadata = stat()
            guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
                  cleanupEligible(directory, metadata: metadata) else { continue }
            let lock = lockDirectory(directory)
            guard lock >= 0 else { continue }
            defer { close(lock) }
            guard fstat(lock, &metadata) == 0, cleanupEligible(directory, metadata: metadata) else { continue }
            // Only the encoder output is disposable. A displaced destination, if any,
            // stays in the directory for recovery.
            _ = unlink(directory.appending(path: stagingFile).path)
            try? FileManager.default.removeItem(at: directory.appending(path: workFolder, directoryHint: .isDirectory))
            _ = rmdir(directory.path)
        }
    }

    private static func cleanupEligible(_ directory: URL, metadata: stat) -> Bool {
        if time(nil) - metadata.st_mtimespec.tv_sec > 60 { return true }
        var entry = stat()
        return lstat(directory.appending(path: stagingFile).path, &entry) == 0
            || lstat(directory.appending(path: workFolder).path, &entry) == 0
    }

    private static func checkSource(_ job: Job) throws {
        let destination = job.destination
        let source = job.source.url
        var sourceStat = stat()
        var destinationStat = stat()
        guard destination.resolvingSymlinksInPath().path != source.standardizedFileURL.resolvingSymlinksInPath().path,
              !(stat(source.path, &sourceStat) == 0 && stat(destination.path, &destinationStat) == 0
                && sourceStat.st_dev == destinationStat.st_dev && sourceStat.st_ino == destinationStat.st_ino) else {
            throw ExportError.destinationIsSource
        }
        if let fingerprint = job.source.fingerprint {
            // A file that can't be read is reported as missing, not as modified.
            guard let current = try? SourceFingerprint.of(source) else {
                throw ExportError.sourceUnavailable(path: fingerprint.path)
            }
            guard fingerprint.isSameContent(as: current) else { throw ExportError.sourceChanged }
        }
    }

    /// Runs ffmpeg with `-progress pipe:1`, reporting the fraction of `duration` done (at most
    /// every half percent) and the speed. Waits for ffmpeg to exit, also when cancelled.
    func runFFmpeg(
        _ arguments: [String], duration: RationalTime, passthroughFailure: String? = nil, progress: (Double, Double?) -> Void
    ) async throws {
        var parser = FFmpegProgress()
        var reported = -1.0
        do {
            try await MediaIngestor.run(Command(ffmpeg, arguments)) { line in
                // Each report ends with `progress=continue` (or `end`), after its time and speed.
                parser.feed(line)
                guard line.hasPrefix("progress="), !parser.isFinished,
                      let fraction = parser.fraction(of: duration) else { return }
                guard fraction - reported >= 0.005 else { return }
                reported = fraction
                progress(fraction, parser.speed)
            }
        } catch let error as ProcessRunnerError {
            try Task.checkCancellation()
            switch error {
            case let .nonZeroExit(_, tail), let .killedBySignal(_, tail):
                let diagnostics = tail.joined(separator: "\n")
                if let passthroughFailure, !Self.hasFileSystemError(tail) {
                    throw ExportError.passthroughNeedsFallback("\(passthroughFailure)\n\n\(error.description)")
                }
                throw ExportError.ffmpegFailed(diagnostics)
            default:
                throw ExportError.ffmpegFailed(error.description)
            }
        }
    }

    private static func hasFileSystemError(_ diagnostics: [String]) -> Bool {
        // ffmpeg reports POSIX file I/O errors in stderr alongside codec and muxer errors.
        let fileErrors = [EACCES, EPERM, ENOSPC, EDQUOT, EROFS, EIO, EFBIG, EMFILE, ENFILE, ENOENT, ENOTDIR, EISDIR]
            .map { String(cString: strerror($0)) }
        return diagnostics.contains { line in
            let message = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return fileErrors.contains { message.hasSuffix($0) }
        }
    }

    private static func publish(_ staging: URL, for job: Job) throws {
        let destination = job.destination
        guard case let .file(encoded) = DestinationState(at: staging), encoded.size > 0 else {
            throw ExportError.missingOutput
        }
        let conflict = ExportError.destinationChanged(path: destination.path)
        guard DestinationState(at: destination) == job.approval.state else { throw conflict }
        if job.approval.state == .vacant {
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw conflict }
                throw saveError(destination)
            }
            return
        }

        // Swapping keeps the displaced entry available for verification even if it
        // changed between the stat and the rename. Give it a name cleanup will preserve.
        let displaced = staging.deletingLastPathComponent().appending(path: "previous-destination")
        guard rename(staging.path, displaced.path) == 0 else { throw saveError(destination) }
        guard renamex_np(displaced.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            let error = errno == ENOENT ? conflict : saveError(destination)
            _ = unlink(displaced.path)  // Still contains our own encode.
            throw error
        }
        if case let .file(approved) = job.approval.state,
           case let .file(previous) = DestinationState(at: displaced), approved.matchesAfterRename(previous) {
            _ = unlink(displaced.path)
            return
        }
        if case let .file(current) = DestinationState(at: destination), encoded.matchesAfterRename(current),
           renamex_np(displaced.path, destination.path, UInt32(RENAME_SWAP)) == 0,
           case let .file(restored) = DestinationState(at: displaced), encoded.matchesAfterRename(restored) {
            _ = unlink(displaced.path)
            throw conflict
        }
        throw ExportError.cannotSave(
            path: destination.path, reason: "The destination changed during publication. The displaced file is at \(displaced.path)."
        )
    }

    private static func saveError(_ destination: URL) -> ExportError {
        ExportError.cannotSave(path: destination.path, reason: String(cString: strerror(errno)))
    }
}

fileprivate enum DestinationState: Sendable, Hashable {
    case vacant
    case file(FileVersion)
    case unavailable

    init(at url: URL) {
        var entry = stat()
        guard lstat(url.path, &entry) == 0 else {
            self = errno == ENOENT ? .vacant : .unavailable
            return
        }
        self = entry.st_mode & S_IFMT == S_IFREG ? .file(FileVersion(entry)) : .unavailable
    }

    struct FileVersion: Sendable, Hashable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ entry: stat) {
            device = entry.st_dev
            inode = entry.st_ino
            size = entry.st_size
            modifiedSeconds = entry.st_mtimespec.tv_sec
            modifiedNanoseconds = entry.st_mtimespec.tv_nsec
            changedSeconds = entry.st_ctimespec.tv_sec
            changedNanoseconds = entry.st_ctimespec.tv_nsec
        }

        // Renaming can change ctime, so compare identity and content metadata.
        func matchesAfterRename(_ other: Self) -> Bool {
            device == other.device && inode == other.inode && size == other.size
                && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
        }
    }
}
