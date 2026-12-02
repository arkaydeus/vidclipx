@preconcurrency import AVFoundation
import Foundation
import Synchronization

public enum IngestError: Error, Sendable, Hashable, CustomStringConvertible {
    case sourceUnreadable(path: String, reason: String)
    case probeFailed(String)
    case unreadableProbe(String)
    case noPlayableStreams
    case conversionFailed(kind: IngestPlan.Kind, details: String)
    case cacheWriteFailed(path: String, reason: String)
    case sourceChanged

    public var description: String {
        switch self {
        case let .sourceUnreadable(path, reason):
            "VidClipX couldn’t read “\((path as NSString).lastPathComponent)”. \(reason)"
        case let .probeFailed(details):
            "ffprobe couldn’t read this file. It may be damaged or not a media file." + (details.isEmpty ? "" : "\n\n\(details)")
        case let .unreadableProbe(details):
            "ffprobe’s description of this file couldn’t be read: \(details)"
        case .noPlayableStreams:
            "This file has no video or audio that VidClipX can preview."
        case let .conversionFailed(kind, details):
            (kind == .remux ? "Remuxing the file for preview failed." : "Creating the preview proxy failed.")
                + (details.isEmpty ? "" : "\n\n\(details)")
        case let .cacheWriteFailed(path, reason):
            "VidClipX couldn’t write its preview cache at \(path): \(reason)"
        case .sourceChanged:
            "The file changed while VidClipX was reading it. Open it again."
        }
    }
}

/// Where ingest is, for the progress shown while a source opens.
public struct IngestProgress: Sendable, Hashable {
    public enum Stage: Sendable, Hashable {
        case probing
        case indexingKeyframes
        case remuxing
        case encodingProxy
    }

    public var stage: Stage
    /// 0…1 when known.
    public var fraction: Double?

    public init(stage: Stage, fraction: Double? = nil) {
        self.stage = stage
        self.fraction = fraction
    }

    public var stageDescription: String {
        switch stage {
        case .probing: "Reading file…"
        case .indexingKeyframes: "Indexing keyframes…"
        case .remuxing: "Remuxing to MP4…"
        case .encodingProxy: "Creating preview proxy…"
        }
    }
}

/// An opened source: the original, the file the player reads, and what ingest learned.
public struct IngestedMedia: Sendable, Hashable {
    /// The original file (symlinks resolved). Export always reads this.
    public var source: URL
    /// What the player reads: the original (direct) or the cached remux/proxy.
    public var previewURL: URL
    public var record: IngestRecord
    public var cache: MediaCacheEntry
    /// The ingest record (probe, plan, keyframe index) came from the cache.
    public var reusedRecord: Bool
    /// The remux or proxy came from the cache (always false for direct previews).
    public var reusedPreview: Bool

    public init(
        source: URL, previewURL: URL, record: IngestRecord, cache: MediaCacheEntry,
        reusedRecord: Bool = false, reusedPreview: Bool = false
    ) {
        self.source = source
        self.previewURL = previewURL
        self.record = record
        self.cache = cache
        self.reusedRecord = reusedRecord
        self.reusedPreview = reusedPreview
    }

    public var info: MediaInfo { record.info }
    public var plan: IngestPlan { record.plan }
    public var keyframes: KeyframeIndex { record.keyframes }
    public var duration: RationalTime? { record.info.duration }
    public var frameGrid: FrameGrid {
        record.info.frameGrid(frameCount: record.keyframes.packetCount > 0 ? record.keyframes.packetCount : nil)
    }
}

/// Opens a source for preview (spec §4.3): probes it with ffprobe, indexes its keyframes,
/// and remuxes it or builds an H.264 proxy when AVFoundation can't play it directly.
/// Results are cached per source version (path, size and mtime) and reused.
public struct MediaIngestor: Sendable {
    public var ffmpeg: URL
    public var ffprobe: URL
    public var cache: MediaCache
    /// Whether AVFoundation can play a file; a direct plan falls back to remux/proxy when not.
    var isPlayable: @Sendable (URL) async -> Bool

    public init(ffmpeg: URL, ffprobe: URL, cache: MediaCache = MediaCache()) {
        self.init(ffmpeg: ffmpeg, ffprobe: ffprobe, cache: cache, isPlayable: Self.avFoundationCanPlay)
    }

    init(ffmpeg: URL, ffprobe: URL, cache: MediaCache, isPlayable: @escaping @Sendable (URL) async -> Bool) {
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.cache = cache
        self.isPlayable = isPlayable
    }

    /// Ingests `source`. Cancelling the task stops ffmpeg/ffprobe and removes partial files.
    public func ingest(
        _ source: URL, progress: @escaping @Sendable (IngestProgress) -> Void = { _ in }
    ) async throws -> IngestedMedia {
        let fingerprint = try SourceFingerprint.of(source)
        let original = URL(filePath: fingerprint.path)
        let entry = cache.entry(for: fingerprint)
        cache.removeStaleVersions(of: fingerprint)

        if let record = IngestRecord.read(from: entry.recordURL),
           record.formatVersion == MediaCache.formatVersion, record.fingerprint == fingerprint {
            if record.plan.kind == .direct {
                return IngestedMedia(source: original, previewURL: original, record: record, cache: entry,
                                     reusedRecord: true, reusedPreview: false)
            }
            if FileManager.default.fileExists(atPath: entry.previewURL.path) {
                return IngestedMedia(source: original, previewURL: entry.previewURL, record: record, cache: entry,
                                     reusedRecord: true, reusedPreview: true)
            }
            // The preview was removed from the cache; rebuild just that.
            let reporter = ProgressReporter(plan: record.plan, report: progress)
            let preview = try await convert(original, info: record.info, plan: record.plan, entry: entry, reporter: reporter)
            try await checkUnchanged(source, fingerprint)
            return IngestedMedia(source: original, previewURL: preview, record: record, cache: entry,
                                 reusedRecord: true, reusedPreview: false)
        }

        progress(IngestProgress(stage: .probing))
        let info = MediaInfo(probe: try await probe(original))
        var plan = try IngestPlanner.plan(for: info)
        if plan.kind == .direct, !(await isPlayable(original)) {
            plan = IngestPlanner.fallback(for: info)
        }
        do { try entry.create() } catch {
            throw IngestError.cacheWriteFailed(path: entry.directory.path, reason: error.localizedDescription)
        }

        let reporter = ProgressReporter(plan: plan, report: progress)
        reporter.report()
        async let keyframes = indexKeyframes(original, info: info, reporter: reporter)
        async let converted: URL? = plan.kind == .direct
            ? nil
            : convert(original, info: info, plan: plan, entry: entry, reporter: reporter)
        let (index, preview) = try await (keyframes, converted)

        try await checkUnchanged(source, fingerprint)
        let record = IngestRecord(fingerprint: fingerprint, info: info, plan: plan, keyframes: index)
        do { try record.write(to: entry.recordURL) } catch {
            throw IngestError.cacheWriteFailed(path: entry.recordURL.path, reason: error.localizedDescription)
        }
        return IngestedMedia(source: original, previewURL: preview ?? original, record: record, cache: entry,
                             reusedRecord: false, reusedPreview: false)
    }

    // MARK: Steps

    func probe(_ source: URL) async throws -> MediaProbe {
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(Command(ffprobe, MediaProbe.arguments(for: source)))
        } catch let error as ProcessRunnerError {
            throw IngestError.probeFailed(Self.details(error))
        }
        return try MediaProbe.decode(Data(result.stdout.utf8))
    }

    func indexKeyframes(_ source: URL, info: MediaInfo, reporter: ProgressReporter) async throws -> KeyframeIndex {
        guard let video = info.video else {
            reporter.keyframes(1)
            return .empty
        }
        let timeBase = video.timeBase ?? RationalTime(value: 1, timescale: 1000)
        var builder = KeyframeIndex.Builder()
        var reported = -1.0
        do {
            try await Self.run(Command(ffprobe, KeyframeIndex.arguments(for: source, streamIndex: video.streamIndex))) { line in
                builder.add(line: line)
                guard let duration = info.duration, let latest = builder.latestPTS else { return }
                let fraction = min(1, max(0, Double(latest) * timeBase.seconds / duration.seconds))
                if fraction - reported >= 0.01 {
                    reported = fraction
                    reporter.keyframes(fraction)
                }
            }
        } catch let error as ProcessRunnerError {
            throw IngestError.probeFailed(Self.details(error))
        }
        reporter.keyframes(1)
        return builder.build(streamIndex: video.streamIndex, timeBase: timeBase)
    }

    func convert(
        _ source: URL, info: MediaInfo, plan: IngestPlan, entry: MediaCacheEntry, reporter: ProgressReporter
    ) async throws -> URL {
        do { try entry.create() } catch {
            throw IngestError.cacheWriteFailed(path: entry.directory.path, reason: error.localizedDescription)
        }
        let output = entry.previewURL
        let partial = entry.partialURL(for: output)
        let arguments = IngestPlanner.ffmpegArguments(plan: plan, info: info, source: source, output: partial)
        var parser = FFmpegProgress()
        var reported = -1.0
        do {
            try await Self.run(Command(ffmpeg, arguments), cleaningUp: partial) { line in
                guard parser.feed(line), let fraction = parser.fraction(of: info.duration) else { return }
                if fraction - reported >= 0.005 || fraction == 1 {
                    reported = fraction
                    reporter.conversion(fraction)
                }
            }
        } catch let error as ProcessRunnerError {
            throw IngestError.conversionFailed(kind: plan.kind, details: Self.details(error))
        }
        try replaceAtomically(output, with: partial)
        return output
    }

    private func checkUnchanged(_ source: URL, _ fingerprint: SourceFingerprint) async throws {
        guard (try? SourceFingerprint.of(source)) == fingerprint else { throw IngestError.sourceChanged }
    }

    // MARK: Helpers

    /// Runs a tool to completion, feeding stdout lines to `onLine`. On failure or cancellation,
    /// `cleaningUp` is deleted once the process has exited (so it can't be recreated).
    static func run(
        _ command: Command, cleaningUp partial: URL? = nil, onLine: (String) -> Void
    ) async throws {
        let (exited, exitSignal) = AsyncStream.makeStream(of: Void.self)
        let stream = ProcessRunner.stream(command, onExit: { exitSignal.finish() })
        do {
            for try await output in stream {
                if case let .stdout(line) = output { onLine(line) }
            }
            // A cancelled consumer ends the stream early without an error.
            try Task.checkCancellation()
        } catch {
            if let partial {
                Task.detached {
                    for await _ in exited {}
                    try? FileManager.default.removeItem(at: partial)
                }
            }
            throw error
        }
        for await _ in exited {}
    }

    private static func details(_ error: ProcessRunnerError) -> String {
        switch error {
        case let .nonZeroExit(_, tail), let .killedBySignal(_, tail):
            tail.joined(separator: "\n")
        default:
            error.description
        }
    }

    static let avFoundationCanPlay: @Sendable (URL) async -> Bool = { url in
        (try? await AVURLAsset(url: url).load(.isPlayable)) ?? false
    }
}

extension IngestPlanner {
    /// Used when AVFoundation turns down a file the planner expected it to play directly.
    public static func fallback(for info: MediaInfo) -> IngestPlan {
        let audio: IngestPlan.AudioAction? = info.audio.map { appleAudioCodecs.contains($0.codec) ? .copy : .encodeAAC }
        guard let video = info.video else { return IngestPlan(kind: .proxy, audio: .encodeAAC) }
        if appleVideoCodecs.contains(video.codec) {
            return IngestPlan(kind: .remux, video: .copy(retagHVC1: video.codec == "hevc"), audio: audio)
        }
        return IngestPlan(kind: .proxy, video: .encodeH264, audio: audio)
    }
}

/// Combines keyframe-index and conversion progress, which run at the same time.
final class ProgressReporter: Sendable {
    private struct State {
        var keyframes: Double?
        var conversion: Double?
    }

    private let plan: IngestPlan
    private let sink: @Sendable (IngestProgress) -> Void
    private let state = Mutex(State())

    init(plan: IngestPlan, report: @escaping @Sendable (IngestProgress) -> Void) {
        self.plan = plan
        sink = report
    }

    func keyframes(_ fraction: Double) {
        state.withLock { $0.keyframes = fraction }
        report()
    }

    func conversion(_ fraction: Double) {
        state.withLock { $0.conversion = fraction }
        report()
    }

    func report() {
        let current = state.withLock { $0 }
        let progress: IngestProgress
        switch plan.kind {
        case .direct:
            progress = IngestProgress(stage: .indexingKeyframes, fraction: current.keyframes)
        case .remux, .proxy:
            // Conversion dominates; keyframe indexing reads the file once, alongside it.
            let fraction: Double? = if current.conversion == nil && current.keyframes == nil {
                nil
            } else {
                0.85 * (current.conversion ?? 0) + 0.15 * (current.keyframes ?? 0)
            }
            progress = IngestProgress(stage: plan.kind == .remux ? .remuxing : .encodingProxy, fraction: fraction)
        }
        sink(progress)
    }
}
