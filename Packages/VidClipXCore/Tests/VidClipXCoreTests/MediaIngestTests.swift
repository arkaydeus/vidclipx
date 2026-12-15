@preconcurrency import AVFoundation
import Darwin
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

    @Test func rejectsManifestFormatsDuringProbe() async throws {
        let file = directory.url.appending(path: "unsupported.m3u8")
        // Format recognition only. The fixture has no external inputs.
        try Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-ENDLIST\n".utf8).write(to: file)
        do {
            _ = try await ingestor.ingest(file)
            Issue.record("Expected probe to reject the manifest format")
        } catch let IngestError.probeFailed(details) {
            #expect(details.contains("not on whitelist"))
        }
    }

    @Test func malformedFrameRateCacheIsRebuilt() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MP4, into: directory.url)
        let media = try await ingestor.ingest(file)
        let url = media.cache.recordURL
        let valid = try String(contentsOf: url, encoding: .utf8)
        let corrupt = valid.replacingOccurrences(of: #""denominator":1,"numerator":24"#,
                                                 with: #""denominator":0,"numerator":24"#)
        try #require(corrupt != valid)
        try Data(corrupt.utf8).write(to: url)
        let recovered = try await ingestor.ingest(file)
        #expect(!recovered.reusedRecord)
        #expect(recovered.frameGrid.rate == FrameRate("24"))
        #expect(try await ingestor.ingest(file).reusedRecord)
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

    @Test func pcmInAPlayableQuickTimeMovieUsesTheOriginal() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264PCMMOV, into: directory.url)
        let unreachable = MediaIngestor(
            ffmpeg: directory.url.appending(path: "missing-ffmpeg"), ffprobe: tools.ffprobe, cache: ingestor.cache
        )
        let media = try await unreachable.ingest(file)
        #expect(media.info.audio?.codec == "pcm_s16le")
        #expect(media.plan == .direct)
        #expect(media.previewURL == media.source)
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
        let fractions = seen.compactMap(\.fraction)
        #expect(fractions == fractions.sorted())

        // Reopening the unchanged file reuses the proxy and the record without running ffmpeg.
        let created = try FileManager.default.attributesOfItem(atPath: media.previewURL.path)[.modificationDate] as? Date
        let again = try await ingestor.ingest(file)
        #expect(again.reusedRecord)
        #expect(again.reusedPreview)
        #expect(again.previewURL == media.previewURL)
        #expect(again.record == media.record)
        #expect(try FileManager.default.attributesOfItem(atPath: again.previewURL.path)[.modificationDate] as? Date == created)
    }

    @Test func av1GetsAPlayableProxyAndReusesIt() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.av1WebM, into: directory.url)
        let media = try await ingestor.ingest(file)
        #expect(media.info.video?.codec == "av1")
        #expect(media.plan.kind == .proxy)
        #expect(try await streams(of: media.previewURL).video == "h264")
        #expect(try await AVURLAsset(url: media.previewURL).load(.isPlayable))
        let cached = try await ingestor.ingest(file)
        #expect(cached.reusedPreview)
        #expect(cached.frameGrid == media.frameGrid)
    }

    @Test func cancellingAProxyStopsFfmpegAndRemovesPartialFiles() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.vp9WebM, into: directory.url)
        let slowFFmpeg = directory.url.appending(path: "slow-ffmpeg")
        try """
        #!/bin/sh
        for last; do :; done
        trap '' TERM
        echo $$ > "$(dirname "$0")/pid"
        echo partial > "$last"
        echo "out_time_us=100000"
        echo "progress=continue"
        exec sleep 30
        """.write(to: slowFFmpeg, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowFFmpeg.path)
        let slow = MediaIngestor(ffmpeg: slowFFmpeg, ffprobe: tools.ffprobe, cache: ingestor.cache)

        let entry = ingestor.cache.entry(for: try SourceFingerprint.of(file))
        let task = Task { try await slow.ingest(file) }
        try await #require(eventually { partialFiles(in: entry.directory).count == 1 })
        let pid = try processID("pid")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(kill(pid, 0) == -1)
        #expect(partialFiles(in: entry.directory).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: entry.previewURL.path))
        #expect(!FileManager.default.fileExists(atPath: entry.recordURL.path))
    }

    @Test func cancellationOfInitialProbeWaitsForReaping() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MP4, into: directory.url)
        let probe = try executable("slow-probe", """
        trap '' TERM
        echo $$ > "$(dirname "$0")/pid"
        exec sleep 30
        """)
        let blocked = MediaIngestor(ffmpeg: tools.ffmpeg, ffprobe: probe, cache: ingestor.cache)
        let task = Task { try await blocked.ingest(file) }
        try await #require(eventually { (try? processID("pid")) != nil })
        let pid = try processID("pid")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(pid, 0) == -1)
    }

    @Test func conversionFailureCancelsAndReapsAnIndexerThatCannotFinishNormally() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        let probe = try executable("slow-index", """
        if [ "$2" = error ] && [ "$3" = -select_streams ]; then
            trap '' TERM
            echo $$ > "$(dirname "$0")/pid"
            exec sleep 30
        fi
        exec "\(tools.ffprobe.path)" "$@"
        """)
        let failed = try executable("fail-conversion", """
        for i in $(seq 1 200); do
            if [ -s "$(dirname "$0")/pid" ]; then exit 7; fi
            sleep 0.02
        done
        exit 8
        """)
        let broken = MediaIngestor(ffmpeg: failed, ffprobe: probe, cache: ingestor.cache)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect {
            try await broken.ingest(file)
        } throws: { error in
            if case .conversionFailed? = error as? IngestError { true } else { false }
        }
        #expect(start.duration(to: clock.now) < .seconds(10))
        #expect(try kill(processID("pid"), 0) == -1)
    }

    @Test func indexFailureLeavesNoPublishedPreviewEvenAfterConversion() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        let marker = directory.url.appending(path: "conversion-validated")
        let probe = try executable("fail-index", """
        if [ "$3" = -select_streams ]; then
            for i in $(seq 1 300); do
                if [ -e "$(dirname "$0")/conversion-validated" ]; then exit 4; fi
                sleep 0.02
            done
            exit 5
        fi
        exec "\(tools.ffprobe.path)" "$@"
        """)
        let broken = MediaIngestor(ffmpeg: tools.ffmpeg, ffprobe: probe, cache: ingestor.cache, isPlayable: { url in
            let playable = await MediaIngestor.avFoundationCanPlay(url)
            if playable { try? Data().write(to: marker) }
            return playable
        })
        await #expect {
            try await broken.ingest(file)
        } throws: { error in
            if case .probeFailed? = error as? IngestError { true } else { false }
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let entry = ingestor.cache.entry(for: try SourceFingerprint.of(file))
        #expect(partialFiles(in: entry.directory).isEmpty)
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
        let updates = Mutex<[Double]>([])
        let again = try await ingestor.ingest(file) { progress in
            if let fraction = progress.fraction { updates.withLock { $0.append(fraction) } }
        }
        let observed = updates.withLock { $0 }
        #expect(observed.first == 0.15)
        #expect(observed.last == 1)
        #expect(observed == observed.sorted())
        #expect(again.reusedRecord)
        #expect(!again.reusedPreview)
        #expect(FileManager.default.fileExists(atPath: again.previewURL.path))
    }

    enum SourceChange: CaseIterable {
        case permissions, rewrite, replacement
    }

    @Test(arguments: SourceChange.allCases)
    func checksTheSourceBeforePublishingARebuiltPreview(change: SourceChange) async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        let first = try await ingestor.ingest(file)
        try FileManager.default.moveItem(at: first.previewURL, to: directory.url.appending(path: "validated.mp4"))
        let mutation = switch change {
        case .permissions: #"chmod 400 "$source""#
        case .rewrite: #"printf x >> "$source""#
        case .replacement: #"cp -p "$source" "$source.new" && mv "$source.new" "$source""#
        }
        let ffmpeg = try executable("change-source", """
        set -e
        for last; do :; done
        cp "$(dirname "$0")/validated.mp4" "$last"
        source="$(dirname "$0")/h264.mkv"
        \(mutation)
        """)
        let rebuilding = MediaIngestor(ffmpeg: ffmpeg, ffprobe: tools.ffprobe, cache: ingestor.cache)
        if change == .permissions {
            let rebuilt = try await rebuilding.ingest(file)
            #expect(rebuilt.reusedRecord && !rebuilt.reusedPreview)
            #expect(FileManager.default.fileExists(atPath: first.previewURL.path))
            #expect(try SourceFingerprint.of(file) != first.record.fingerprint)
        } else {
            await #expect(throws: IngestError.sourceChanged) { try await rebuilding.ingest(file) }
            #expect(!FileManager.default.fileExists(atPath: first.previewURL.path))
        }
        if change == .replacement {
            let current = try SourceFingerprint.of(file)
            #expect(current.inode != first.record.fingerprint.inode)
            #expect(ProjectSource(fingerprint: first.record.fingerprint).matches(current))
        }
        #expect(partialFiles(in: first.cache.directory).isEmpty)
    }

    /// Two rebuilds of the same file overlap across a permission change. Neither may remove the
    /// other's preview, whichever publishes first.
    @Test(arguments: [false, true])
    func overlappingRebuildsAcrossAPermissionChangeKeepEachOthersPreview(olderFinishesFirst: Bool) async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        let first = try await ingestor.ingest(file)
        try FileManager.default.moveItem(at: first.previewURL, to: directory.url.appending(path: "validated.mp4"))
        func gated(_ name: String) throws -> MediaIngestor {
            let ffmpeg = try executable("gate-\(name)", """
            set -e
            for last; do :; done
            dir="$(dirname "$0")"
            cp "$dir/validated.mp4" "$last"
            touch "$dir/started-\(name)"
            while [ ! -f "$dir/release-\(name)" ]; do sleep 0.02; done
            """)
            return MediaIngestor(ffmpeg: ffmpeg, ffprobe: tools.ffprobe, cache: ingestor.cache)
        }
        func started(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: directory.url.appending(path: "started-\(name)").path)
        }
        func release(_ name: String) throws { try Data().write(to: directory.url.appending(path: "release-\(name)")) }

        let older = try gated("older")
        let olderTask = Task { try await older.ingest(file) }
        defer { olderTask.cancel() }
        try await #require(eventually { started("older") })
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        let newer = try gated("newer")
        let newerTask = Task { try await newer.ingest(file) }
        defer { newerTask.cancel() }
        try await #require(eventually { started("newer") })
        #expect(partialFiles(in: first.cache.directory).count == 2)

        let (firstName, secondName) = olderFinishesFirst ? ("older", "newer") : ("newer", "older")
        let (firstTask, secondTask) = olderFinishesFirst ? (olderTask, newerTask) : (newerTask, olderTask)
        try release(firstName)
        let published = try await firstTask.value
        // The other rebuild's staged preview survives the first publication.
        #expect(partialFiles(in: first.cache.directory).count == 1)
        try release(secondName)
        let republished = try await secondTask.value
        #expect(published.cache == republished.cache)
        #expect(published.cache == first.cache)
        #expect(partialFiles(in: first.cache.directory).isEmpty)
        #expect(try await AVURLAsset(url: republished.previewURL).load(.isPlayable))
        // The metadata-only change keeps the cache entry, so the next open reuses everything.
        let reopened = try await ingestor.ingest(file)
        #expect(reopened.reusedRecord && reopened.reusedPreview)
    }

    @Test func corruptCachedPreviewIsRebuiltOnRetry() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MKV, into: directory.url)
        let first = try await ingestor.ingest(file)
        try Data("not an MP4".utf8).write(to: first.previewURL, options: .atomic)
        let repaired = try await ingestor.ingest(file)
        #expect(repaired.reusedRecord)
        #expect(!repaired.reusedPreview)
        #expect(try await AVURLAsset(url: repaired.previewURL).load(.isPlayable))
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

    @Test(arguments: [false, true])
    func variableFrameIntervalsDrivePreviewSeeksAndThumbnails(proxy: Bool) async throws {
        let file = directory.url.appending(path: proxy ? "variable.webm" : "variable.mp4")
        let codec = proxy ? ["-c:v", "libaom-av1", "-cpu-used", "8", "-threads", "2"] : ["-c:v", "libx264"]
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10:duration=1",
            "-vf", "select=eq(n\\,0)+eq(n\\,1)+eq(n\\,9)", "-fps_mode", "vfr",
        ] + codec + ["-pix_fmt", "yuv420p", file.path]))
        let media = try await ingestor.ingest(file)
        #expect(media.plan.kind == (proxy ? .proxy : .direct))
        let grid = media.frameGrid
        #expect(grid.presentationTimes?.map(\.seconds) == [0, 0.1, 0.9])
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: media.previewURL))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let thumbnails = ThumbnailCache(media: media.previewURL, directory: media.cache.thumbnailsDirectory, grid: grid)
        for frame in Int64(0)...2 {
            let (_, time) = try await generator.image(at: grid.seekTime(forFrame: frame).cmTime)
            #expect(RationalTime(time) == grid.time(ofFrame: frame))
            #expect(try await thumbnails.image(forFrame: frame).width > 0)
        }
        let thumbnailsOnDisk = try (Int64(0)...2).map { try Data(contentsOf: thumbnails.fileURL(forFrame: $0)) }
        #expect(Set(thumbnailsOnDisk).count == 3)
    }

    @Test func nonzeroSourceKeyframesLineUpWithTheRemuxedPreview() async throws {
        let original = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MP4, into: directory.url)
        let file = directory.url.appending(path: "nonzero.ts")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-i", original.path, "-c", "copy", "-f", "mpegts", file.path,
        ]))
        let media = try await ingestor.ingest(file)
        #expect(media.plan.kind == .remux)
        #expect(try #require(media.keyframes.times.first).seconds > 1)
        let remuxIndex = try await ingestor.indexKeyframes(
            media.previewURL, info: MediaInfo(probe: ingestor.probe(media.previewURL)),
            reporter: ProgressReporter(plan: .direct) { _ in }
        )
        let raw = remuxIndex.times.map(\.seconds)
        let normalized = media.previewKeyframeTimes.map(\.seconds)
        let firstDisplay = try #require(media.frameGrid.presentationTimes?.first).seconds
        let firstPacket = try #require(raw.first)
        #expect(normalized.count == raw.count)
        for (actual, packet) in zip(normalized, raw) {
            #expect(abs(actual - (packet - firstPacket + firstDisplay)) < 0.002)
        }
    }

    @Test func delayedWaveformHasSilentLeadIn() async throws {
        let file = directory.url.appending(path: "late-audio.mov")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=2",
            "-itsoffset", "1", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1",
            "-c:v", "libx264", "-c:a", "pcm_s16le", file.path,
        ]))
        let media = try await ingestor.ingest(file)
        let peaks = try #require(try await WaveformExtractor.extract(from: media.previewURL))
        #expect(peaks.maxPeak(from: 0, to: 1) == 0)
        #expect(peaks.maxPeak(from: 1, to: 1.02) > 0.1)
        #expect(abs(peaks.duration - 2) < 0.02)
    }

    @Test func waveformPreservesAnAudioTrackDiscontinuity() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264PCMMOV, into: directory.url)
        let asset = AVURLAsset(url: file)
        let original = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let composition = AVMutableComposition()
        let audio = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let tone = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 4))
        try audio.insertTimeRange(tone, of: original, at: CMTime(value: 1, timescale: 2))
        try audio.insertTimeRange(tone, of: original, at: CMTime(value: 3, timescale: 2))

        let peaks = try #require(try await WaveformExtractor.extract(from: composition))
        #expect(peaks.maxPeak(from: 0, to: 0.49) == 0)
        #expect(peaks.maxPeak(from: 0.51, to: 0.73) > 0.1)
        #expect(peaks.maxPeak(from: 0.77, to: 1.49) == 0)
        #expect(peaks.maxPeak(from: 1.51, to: 1.73) > 0.1)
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

    private func executable(_ name: String, _ script: String) throws -> URL {
        let file = directory.url.appending(path: name)
        try ("#!/bin/sh\n" + script + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private func processID(_ name: String) throws -> pid_t {
        let content = try String(contentsOf: directory.url.appending(path: name), encoding: .utf8)
        return try #require(pid_t(content.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func partialFiles(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.contains(".partial.") }
    }
}
