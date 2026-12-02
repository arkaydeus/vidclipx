@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import VidClipXCore

/// Ingest against synthetic sources made with the managed ffmpeg (spec §9).
@Suite(.enabled(if: ManagedMediaTools.available, "Managed ffmpeg/ffprobe are not installed"))
struct MediaIngestTests {
    let directory: TemporaryDirectory
    let ingestor: MediaIngestor
    let tools = ManagedMediaTools.paths!

    init() throws {
        directory = try TemporaryDirectory()
        ingestor = MediaIngestor(
            ffmpeg: ManagedMediaTools.paths!.ffmpeg, ffprobe: ManagedMediaTools.paths!.ffprobe,
            cache: MediaCache(root: directory.url.appending(path: "cache/media"))
        )
    }

    // MARK: Direct

    @Test(arguments: [SyntheticMedia.h264MP4, SyntheticMedia.hevcMOV])
    func appleCodecsInMP4AndMOVPreviewDirectly(source: SyntheticMedia.Source) async throws {
        let file = try await SyntheticMedia.shared.copy(of: source, into: directory.url)
        let media = try await ingestor.ingest(file)
        #expect(media.plan == .direct)
        #expect(media.previewURL == media.source)
        #expect(!FileManager.default.fileExists(atPath: media.cache.previewURL.path))
        try expectProbe(media, source: source)
    }

    @Test func probesStreamsFrameRateDurationAndKeyframes() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MP4, into: directory.url)
        let media = try await ingestor.ingest(file)
        #expect(media.info.container == .quickTime)
        #expect(media.info.video?.codec == "h264")
        #expect(media.info.video?.width == 320)
        #expect(media.info.audio?.codec == "aac")
        #expect(media.info.audio?.sampleRate == 48000)
        #expect(media.info.video?.frameRate == FrameRate(numerator: 24, denominator: 1))
        #expect(media.keyframes.times == [
            .zero, RationalTime(value: 1, timescale: 2), RationalTime(value: 1, timescale: 1), RationalTime(value: 3, timescale: 2),
        ])
        #expect(media.frameGrid.frameCount == 48)
        let duration = try #require(media.duration)
        #expect(abs(duration.seconds - 2) < 0.05)
    }

    // MARK: Remux

    @Test(arguments: [SyntheticMedia.h264MKV, SyntheticMedia.hevcMKV])
    func appleCodecsInMatroskaAreRemuxedLosslessly(source: SyntheticMedia.Source) async throws {
        let file = try await SyntheticMedia.shared.copy(of: source, into: directory.url)
        let checksum = try Checksum.sha256(of: file)
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date

        let media = try await ingestor.ingest(file)
        #expect(media.plan.kind == .remux)
        #expect(media.previewURL == media.cache.previewURL)
        #expect(media.previewURL.path.hasPrefix(directory.url.appending(path: "cache/media").path))
        try expectProbe(media, source: source)

        // The original is untouched.
        #expect(try Checksum.sha256(of: file) == checksum)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == modified)

        // The preview holds the same video packets, tagged for Apple players, and AVFoundation plays it.
        let preview = try await streams(of: media.previewURL)
        let codec = media.info.video!.codec
        #expect(preview.video == codec)
        #expect(preview.tag == (codec == "hevc" ? "hvc1" : "avc1"))
        #expect(preview.audio == "aac")
        #expect(preview.frames == media.keyframes.packetCount)
        #expect(try await AVURLAsset(url: media.previewURL).load(.isPlayable))
        let copied = try await ingestor.indexKeyframes(
            media.previewURL, info: MediaInfo(probe: ingestor.probe(media.previewURL)),
            reporter: ProgressReporter(plan: .direct) { _ in }
        )
        #expect(copied.times == media.keyframes.times)
    }

    // MARK: Proxy

    @Test func vp9GetsACachedHardwareH264ProxyWithProgress() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.vp9WebM, into: directory.url)
        let updates = Mutex<[IngestProgress]>([])
        let media = try await ingestor.ingest(file) { progress in updates.withLock { $0.append(progress) } }
        #expect(media.plan == IngestPlan(kind: .proxy, video: .encodeH264, audio: .encodeAAC))
        #expect(!media.reusedPreview)
        try expectProbe(media, source: SyntheticMedia.vp9WebM)

        let preview = try await streams(of: media.previewURL)
        #expect(preview.video == "h264")
        #expect(preview.audio == "aac")
        #expect(preview.frames == 48)
        #expect(try await AVURLAsset(url: media.previewURL).load(.isPlayable))

        let seen = updates.withLock { $0 }
        #expect(seen.first?.stage == .probing)
        #expect(seen.contains { $0.stage == .encodingProxy })
        #expect(seen.last == IngestProgress(stage: .encodingProxy, fraction: 1))

        // Reopening the unchanged file reuses the proxy and the record without running ffmpeg.
        let created = try FileManager.default.attributesOfItem(atPath: media.previewURL.path)[.modificationDate] as? Date
        let again = try await ingestor.ingest(file)
        #expect(again.reusedRecord)
        #expect(again.reusedPreview)
        #expect(again.previewURL == media.previewURL)
        #expect(again.record == media.record)
        #expect(try FileManager.default.attributesOfItem(atPath: again.previewURL.path)[.modificationDate] as? Date == created)
    }

    @Test func cancellingAProxyStopsFfmpegAndRemovesPartialFiles() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.vp9WebM, into: directory.url)
        let slowFFmpeg = directory.url.appending(path: "slow-ffmpeg")
        try """
        #!/bin/sh
        for last; do :; done
        echo partial > "$last"
        echo "out_time_us=100000"
        echo "progress=continue"
        exec sleep 30
        """.write(to: slowFFmpeg, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowFFmpeg.path)
        let slow = MediaIngestor(ffmpeg: slowFFmpeg, ffprobe: tools.ffprobe, cache: ingestor.cache)

        let entry = ingestor.cache.entry(for: try SourceFingerprint.of(file))
        let task = Task { try await slow.ingest(file) }
        #expect(try await eventually { partialFiles(in: entry.directory).count == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(try await eventually { partialFiles(in: entry.directory).isEmpty })
        #expect(!FileManager.default.fileExists(atPath: entry.previewURL.path))
        #expect(!FileManager.default.fileExists(atPath: entry.recordURL.path))
    }

    // MARK: Cache

    @Test func changedSourcesAreReingestedAndTheirOldCacheRemoved() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        let first = try await ingestor.ingest(file)
        #expect(!first.reusedRecord)
        _ = try await WaveformExtractor.peaks(for: first.previewURL, cachedAt: first.cache.waveformURL)

        let unchanged = try await ingestor.ingest(file)
        #expect(unchanged.reusedRecord && unchanged.reusedPreview)
        #expect(unchanged.cache == first.cache)

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
        let touched = try await ingestor.ingest(file)
        #expect(!touched.reusedRecord)
        #expect(!touched.reusedPreview)
        #expect(touched.cache != first.cache)
        #expect(!FileManager.default.fileExists(atPath: first.cache.directory.path))
        #expect(!FileManager.default.fileExists(atPath: touched.cache.waveformURL.path))
        #expect(FileManager.default.fileExists(atPath: touched.previewURL.path))
    }

    @Test func aMissingPreviewIsRebuiltFromTheCachedRecord() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        let first = try await ingestor.ingest(file)
        try FileManager.default.removeItem(at: first.previewURL)
        let again = try await ingestor.ingest(file)
        #expect(again.reusedRecord)
        #expect(!again.reusedPreview)
        #expect(FileManager.default.fileExists(atPath: again.previewURL.path))
    }

    @Test func unreadableFilesFailWithAProbeError() async throws {
        let file = directory.url.appending(path: "not-media.mp4")
        try Data("hello".utf8).write(to: file)
        await #expect {
            try await ingestor.ingest(file)
        } throws: { error in
            if case .probeFailed? = error as? IngestError { true } else { false }
        }
    }

    // MARK: Seeking, waveform, thumbnails

    /// Seeking to a grid frame with zero tolerance lands on exactly that frame, including in
    /// a remux whose Matroska timestamps were rounded to milliseconds.
    @Test(arguments: [SyntheticMedia.h264MP4, SyntheticMedia.h264MKV, SyntheticMedia.hevcMOV])
    func gridSeeksAreFrameAccurate(source: SyntheticMedia.Source) async throws {
        let file = try await SyntheticMedia.shared.copy(of: source, into: directory.url)
        let media = try await ingestor.ingest(file)
        let grid = media.frameGrid
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: media.previewURL))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 64, height: 36)
        let lastFrame = grid.lastFrame(duration: media.duration)
        for frame in [0, 1, 2, 11, 12, 13, lastFrame - 1, lastFrame] {
            let (_, actual) = try await generator.image(at: grid.seekTime(forFrame: frame).cmTime)
            #expect(grid.frame(at: actual) == frame, "frame \(frame) of \(source.name) came back at \(actual.seconds)")
        }
    }

    @Test func waveformPeaksAreExtractedAndCachedToDisk() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MP4, into: directory.url)
        let media = try await ingestor.ingest(file)
        let peaks = try #require(try await WaveformExtractor.peaks(for: media.previewURL, cachedAt: media.cache.waveformURL))
        #expect(peaks.sampleRate == 48000)
        #expect(abs(peaks.duration - 2) < 0.05)
        // ffmpeg's sine source has an amplitude of 1/8.
        let middle = peaks.peaks[peaks.peaks.count / 4..<peaks.peaks.count * 3 / 4]
        #expect(middle.allSatisfy { (28...36).contains($0) }, "\(Array(middle.prefix(8)))")

        let cached = try Data(contentsOf: media.cache.waveformURL)
        #expect(WaveformPeaks.decode(cached) == peaks)
        // A second request reads the cache even if the media is gone.
        let fromDisk = try await WaveformExtractor.peaks(for: directory.url.appending(path: "gone.mp4"), cachedAt: media.cache.waveformURL)
        #expect(fromDisk == peaks)
    }

    @Test func filmstripThumbnailsAreGeneratedAndCachedToDisk() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.vp9WebM, into: directory.url)
        let media = try await ingestor.ingest(file)
        let cache = ThumbnailCache(media: media.previewURL, directory: media.cache.thumbnailsDirectory, grid: media.frameGrid, maximumHeight: 90)
        let image = try await cache.image(forFrame: 24)
        #expect(image.height == 90)
        #expect(image.width == 160)
        #expect(FileManager.default.fileExists(atPath: cache.fileURL(forFrame: 24).path))

        let offline = ThumbnailCache(
            media: directory.url.appending(path: "gone.mp4"), directory: media.cache.thumbnailsDirectory,
            grid: media.frameGrid, maximumHeight: 90
        )
        #expect(try await offline.image(forFrame: 24).width == 160)
        await #expect(throws: (any Error).self) { try await offline.image(forFrame: 0) }
    }

    // MARK: Helpers

    private func expectProbe(_ media: IngestedMedia, source: SyntheticMedia.Source) throws {
        #expect(media.info.video?.frameRate == FrameRate(source.rate))
        #expect(media.keyframes.times == SyntheticMedia.expectedKeyframes(source), "\(source.name)")
        let duration = try #require(media.duration)
        #expect(abs(duration.seconds - Double(source.seconds)) < 0.1)
        #expect(media.info.audio != nil)
    }

    private func streams(of file: URL) async throws -> (video: String?, tag: String?, audio: String?, frames: Int64?) {
        let probe = try await ingestor.probe(file)
        let video = probe.streams.first { $0.codecType == "video" }
        let audio = probe.streams.first { $0.codecType == "audio" }
        return (video?.codecName, video?.codecTagString, audio?.codecName, video?.frameCount.flatMap { Int64($0) })
    }

    private func partialFiles(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.contains(".partial.") }
    }
}
