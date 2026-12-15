@preconcurrency import AVFoundation
import Foundation
import Synchronization

public enum IngestError: Error, Sendable, Hashable, CustomStringConvertible {
    case sourceUnreadable(path: String, reason: String)
    case probeFailed(String)
    case unreadableProbe(String)
    case noPlayableStreams
    case previewUnavailable(String)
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
        case let .previewUnavailable(details):
            "VidClipX couldn’t read the preview. Check the source and try again.\n\n" + details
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
    public var duration: RationalTime? { record.previewTiming?.duration ?? record.info.duration }
    public var frameGrid: FrameGrid {
        let fallback = record.info.frameGrid(frameCount: record.keyframes.packetCount > 0 ? record.keyframes.packetCount : nil)
        return FrameGrid(
            rate: fallback.rate, frameCount: fallback.frameCount,
            presentationTimes: record.previewTiming?.videoFrameTimes, videoEnd: record.previewTiming?.videoEnd
        )
    }

    /// Source keyframes on the preview's timeline. The video's first presented sample
    /// anchors the mapping even when audio starts ahead of video or remuxing rebases PTS.
    public var previewKeyframeTimes: [RationalTime] {
        let firstSource = keyframes.firstPresentationPTS.map(keyframes.time(ofPTS:)) ?? .zero
        let firstPreview = record.previewTiming?.videoFrameTimes.first ?? .zero
        let offset = CMTimeSubtract(firstPreview.cmTime, firstSource.cmTime)
        let end = record.previewTiming?.videoEnd ?? duration
        return keyframes.times.compactMap { time in
            guard let mapped = RationalTime(CMTimeAdd(time.cmTime, offset)), mapped >= max(.zero, firstPreview),
                  end.map({ mapped < $0 }) ?? true else { return nil }
            return mapped
        }
    }
}

/// Opens a source for preview (spec §4.3): probes it with ffprobe, indexes its keyframes,
/// and remuxes it or builds an H.264 proxy when AVFoundation can't play it directly.
/// Results are cached per source fingerprint and reused.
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
        try Task.checkCancellation()
        let fingerprint = try SourceFingerprint.of(source)
        let original = URL(filePath: fingerprint.path)
        let entry = cache.entry(for: fingerprint)
        // A record written before a metadata-only change (ctime) still describes the content.
        let cached = IngestRecord.read(from: entry.recordURL).flatMap { record -> IngestRecord? in
            guard record.formatVersion == MediaCache.formatVersion, record.fingerprint.isSameContent(as: fingerprint)
            else { return nil }
            var record = record
            record.fingerprint = fingerprint
            return record
        }
        if let cached {
            let direct = cached.plan.kind == .direct
            let preview = direct ? original : entry.previewURL
            if FileManager.default.fileExists(atPath: preview.path), await isPlayable(preview) {
                try checkUnchanged(source, fingerprint)
                return IngestedMedia(source: original, previewURL: preview, record: cached, cache: entry,
                                     reusedRecord: true, reusedPreview: !direct)
            }
        }

        var probedInfo: MediaInfo
        var plan: IngestPlan
        if let cached {
            probedInfo = cached.plan.kind == .direct ? MediaInfo(probe: cached.info.probe) : cached.info
            plan = cached.plan.kind == .direct ? IngestPlanner.fallback(for: probedInfo) : cached.plan
        } else {
            progress(IngestProgress(stage: .probing))
            probedInfo = MediaInfo(probe: try await probe(original))
            plan = try IngestPlanner.plan(for: probedInfo)
            if plan.kind == .direct, !(await isPlayable(original)) {
                plan = IngestPlanner.fallback(for: probedInfo)
            }
        }
        if plan.kind == .direct, probedInfo.container == .quickTime,
           let selectedAudio = try? await Self.directAudioStream(in: original, info: probedInfo) {
            probedInfo.audio = selectedAudio
        }
        let info = probedInfo
        try Task.checkCancellation()

        let staged = plan.kind == .direct ? nil : entry.partialURL(for: entry.previewURL)
        let entryName = entry.directory.lastPathComponent
        if staged != nil {
            // Check the source and register the staging entry under the same lock used to prune
            // other versions, so another ingest of this path cannot remove it while it is written.
            try Self.cachePublication.withLock { staging in
                try checkUnchanged(source, fingerprint)
                try entry.createForIngest()
                staging[entryName, default: 0] += 1
            }
        }
        defer {
            if let staged {
                try? FileManager.default.removeItem(at: staged)
                Self.cachePublication.withLock { staging in
                    staging[entryName, default: 1] -= 1
                    if staging[entryName] == 0 { staging[entryName] = nil }
                }
            }
        }
        let reporter = ProgressReporter(plan: plan, cachedIndex: cached != nil, report: progress)
        reporter.report()

        let selectedPlan = plan
        var index = cached?.keyframes ?? .empty
        var timing: PreviewTiming?
        try await withThrowingTaskGroup(of: IngestStep.self) { group in
            if cached == nil {
                group.addTask { .indexed(try await indexKeyframes(original, info: info, reporter: reporter)) }
            }
            group.addTask {
                let asset: URL
                if let staged {
                    try await convert(original, info: info, plan: selectedPlan, output: staged, reporter: reporter)
                    asset = staged
                    guard await isPlayable(asset) else {
                        throw IngestError.conversionFailed(kind: selectedPlan.kind, details: "The generated MP4 could not be played.")
                    }
                } else {
                    asset = original
                }
                try Task.checkCancellation()
                do {
                    return .timed(try await PreviewTiming.read(from: asset, hasVideo: info.video != nil))
                } catch {
                    try Task.checkCancellation()
                    throw IngestError.previewUnavailable(error.localizedDescription)
                }
            }
            for try await step in group {
                switch step {
                case let .indexed(result): index = result
                case let .timed(result): timing = result
                }
            }
        }

        let record = IngestRecord(fingerprint: fingerprint, info: info, plan: plan, keyframes: index, previewTiming: timing)
        try Self.cachePublication.withLock { staging in
            try checkUnchanged(source, fingerprint)
            try entry.createForIngest()
            do { try record.write(to: entry.recordURL) } catch {
                throw IngestError.cacheWriteFailed(path: entry.recordURL.path, reason: error.localizedDescription)
            }
            if let staged { try replaceAtomically(entry.previewURL, with: staged) }
            cache.removeStaleVersions(of: fingerprint, keeping: Set(staging.keys))
        }
        reporter.finish()
        return IngestedMedia(source: original, previewURL: staged == nil ? original : entry.previewURL,
                             record: record, cache: entry, reusedRecord: cached != nil, reusedPreview: false)
    }

    /// Serializes source checks, publication and pruning. Holds the number of ingests staging
    /// a preview in each cache entry, so pruning keeps those entries.
    private static let cachePublication = Mutex([String: Int]())

    private enum IngestStep: Sendable {
        case indexed(KeyframeIndex)
        case timed(PreviewTiming)
    }

    // MARK: Steps

    func probe(_ source: URL) async throws -> MediaProbe {
        var lines: [String] = []
        do {
            try await Self.run(Command(ffprobe, MediaProbe.arguments(for: source))) { lines.append($0) }
        } catch let error as ProcessRunnerError {
            throw IngestError.probeFailed(Self.details(error))
        }
        return try MediaProbe.decode(Data(lines.joined(separator: "\n").utf8))
    }

    /// Direct QuickTime previews may enable a track other than ffprobe's first audio stream.
    private static func directAudioStream(in url: URL, info: MediaInfo) async throws -> MediaInfo.Audio? {
        let streams = info.probe.streams.filter { $0.codecType == "audio" }
        guard streams.count > 1 else { return info.audio }
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        guard let selected = try await EditedPreviewBuilder.selectAudioTrack(from: tracks) else { return nil }
        if let match = streams.first(where: { stream in
            guard let id = stream.id else { return false }
            let number = id.hasPrefix("0x") ? UInt32(id.dropFirst(2), radix: 16) : UInt32(id)
            return number.map { Int32(bitPattern: $0) == selected.trackID } ?? false
        }) {
            return MediaInfo.Audio(stream: match)
        }
        guard tracks.count == streams.count, let index = tracks.firstIndex(where: { $0.trackID == selected.trackID })
        else { return nil }
        return MediaInfo.Audio(stream: streams[index])
    }

    func indexKeyframes(_ source: URL, info: MediaInfo, reporter: ProgressReporter) async throws -> KeyframeIndex {
        guard let video = info.video else {
            reporter.keyframes(1)
            return .empty
        }
        let timeBase = video.timeBase ?? RationalTime(value: 1, timescale: 1000)
        let start = info.probe.streams.first { $0.index == video.streamIndex }?.startPTS
        var builder = KeyframeIndex.Builder()
        var reported = -1.0
        do {
            try await Self.run(Command(ffprobe, KeyframeIndex.arguments(for: source, streamIndex: video.streamIndex))) { line in
                builder.add(line: line)
                guard let duration = info.duration, let latest = builder.latestPTS else { return }
                let elapsed = (Double(latest) - Double(start ?? 0)) * timeBase.seconds
                let fraction = min(1, max(0, elapsed / duration.seconds))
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

    private func convert(
        _ source: URL, info: MediaInfo, plan: IngestPlan, output: URL, reporter: ProgressReporter
    ) async throws {
        let arguments = IngestPlanner.ffmpegArguments(plan: plan, info: info, source: source, output: output)
        var parser = FFmpegProgress()
        var reported = -1.0
        do {
            try await Self.run(Command(ffmpeg, arguments)) { line in
                guard parser.feed(line), let fraction = parser.fraction(of: info.duration) else { return }
                if fraction - reported >= 0.005 {
                    reported = fraction
                    reporter.conversion(fraction)
                }
            }
        } catch let error as ProcessRunnerError {
            throw IngestError.conversionFailed(kind: plan.kind, details: Self.details(error))
        }
    }

    private func checkUnchanged(_ source: URL, _ fingerprint: SourceFingerprint) throws {
        try Task.checkCancellation()
        guard fingerprint.matchesFile(at: source) else { throw IngestError.sourceChanged }
    }

    // MARK: Helpers

    /// The output stream can end as soon as its consumer cancels. The exit signal
    /// waits for reaping even in a cancelled task, before callers remove staging files.
    static func run(_ command: Command, onLine: (String) -> Void) async throws {
        try Task.checkCancellation()
        let exited = ExitSignal()
        do {
            for try await output in ProcessRunner.stream(command, onExit: { exited.fire() }) {
                if case let .stdout(line) = output { onLine(line) }
            }
        } catch {
            await exited.wait()
            try Task.checkCancellation()
            throw error
        }
        await exited.wait()
        try Task.checkCancellation()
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

/// Combines keyframe-index and conversion progress, which run at the same time.
final class ProgressReporter: Sendable {
    private struct State {
        var keyframes: Double?
        var conversion: Double?
    }

    private let plan: IngestPlan
    private let sink: @Sendable (IngestProgress) -> Void
    private let state: Mutex<State>

    init(plan: IngestPlan, cachedIndex: Bool = false, report: @escaping @Sendable (IngestProgress) -> Void) {
        self.plan = plan
        sink = report
        state = Mutex(State(keyframes: cachedIndex ? 1 : nil))
    }

    func keyframes(_ fraction: Double) {
        state.withLock {
            $0.keyframes = max($0.keyframes ?? 0, fraction)
            emit($0)
        }
    }

    func conversion(_ fraction: Double) {
        state.withLock {
            $0.conversion = max($0.conversion ?? 0, fraction)
            emit($0)
        }
    }

    func report() {
        state.withLock { emit($0) }
    }

    func finish() {
        state.withLock { _ in sink(IngestProgress(stage: stage, fraction: 1)) }
    }

    private var stage: IngestProgress.Stage {
        switch plan.kind {
        case .direct: .indexingKeyframes
        case .remux: .remuxing
        case .proxy: .encodingProxy
        }
    }

    private func emit(_ current: State) {
        let fraction: Double? = switch plan.kind {
        case .direct:
            current.keyframes
        case .remux, .proxy:
            if current.conversion == nil && current.keyframes == nil {
                nil
            } else {
                0.85 * (current.conversion ?? 0) + 0.15 * (current.keyframes ?? 0)
            }
        }
        // Reserve the terminal value for a preview that has been checked and published.
        sink(IngestProgress(stage: stage, fraction: fraction.map { min(0.99, $0) }))
    }
}
