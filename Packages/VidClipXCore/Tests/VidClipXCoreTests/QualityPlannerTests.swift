import Foundation
import Synchronization
import Testing
@testable import VidClipXCore

@Suite struct FormatSelectorTests {
    @Test func heightSelectorKeepsAllCodecTiersWithinTheCap() {
        let selector = FormatSelector.forHeight(1080)
        #expect(selector.components(separatedBy: "[height<=1080]").count == 10)
        #expect(!selector.contains("[height=1080]"))
        #expect(selector.range(of: "h264")!.lowerBound < selector.range(of: "hevc")!.lowerBound)
        #expect(selector.contains("b[height<=1080][vcodec~='(?i)^(avc|h264)']"))
        #expect(selector.contains("+(\(FormatSelector.audioOnly))"))
    }

    @Test func audioAndBestSelectors() {
        #expect(FormatSelector.selector(for: .audioOnly) == "ba[ext=m4a]/ba[acodec~='(?i)^(mp4a|aac)']/ba")
        #expect(FormatSelector.selector(for: .best) == "bv*+ba/b")
    }
}

@Suite struct QualityPlannerTests {
    @Test func offersOnlyAvailableHeightsPlusBestAndAudio() {
        let options = QualityPlanner.options(for: Fixtures.youtube)
        #expect(options.map(\.quality) == [
            .best, .height(2160), .height(1440), .height(1080), .height(720), .height(360), .height(144), .audioOnly,
        ])
    }

    @Test func labelsEachQualityWithTheCodecItWillGet() {
        let labels = QualityPlanner.options(for: Fixtures.youtube).map(\.label)
        #expect(labels == [
            "Best · 2160p AV1 (needs preview proxy)",
            "2160p max · 1080p · H.264",
            "1440p max · 1080p · H.264",
            "1080p · H.264",
            "720p · H.264",
            "360p · H.264",
            "144p · H.264",
            "Audio only · AAC",
        ])
    }

    @Test func predictsHEVCOverOtherCodecsWhenThereIsNoH264() {
        let metadata = VideoMetadata(id: "x", title: "x", formats: [
            VideoFormat(formatID: "v1", ext: "webm", vcodec: "vp9", acodec: "none", height: 1080, tbr: 5000),
            VideoFormat(formatID: "v2", ext: "mp4", vcodec: "hvc1.1.6.L120.90", acodec: "none", height: 1080, tbr: 3000),
            VideoFormat(formatID: "a1", ext: "webm", vcodec: "none", acodec: "opus", tbr: 128),
        ])
        let options = QualityPlanner.options(for: metadata)
        let option = try! #require(options.first { $0.quality == .height(1080) })
        #expect(option.label == "1080p · HEVC")
        #expect(!option.needsPreviewProxy)
        // No m4a: the label reflects the opus fallback.
        #expect(options.last?.label == "Audio only · Opus")
    }

    @Test func highFrameRatesAppearInTheLabel() {
        let metadata = VideoMetadata(id: "x", title: "x", formats: [
            VideoFormat(formatID: "v", ext: "mp4", vcodec: "avc1.64002a", acodec: "mp4a.40.2", height: 1080, fps: 59.94),
        ])
        let options = QualityPlanner.options(for: metadata)
        #expect(options.map(\.label) == ["Best · 1080p60 H.264", "1080p60 · H.264", "Audio only · AAC"])
        #expect(options.last?.extractAudio == true)
    }

    @Test func estimatesSizeFromVideoPlusAudio() {
        let option = QualityPlanner.options(for: Fixtures.youtube).first { $0.quality == .height(1080) }
        #expect(option?.estimatedSize == Int64(103_300_000))
        let audio = QualityPlanner.options(for: Fixtures.youtube).last
        #expect(audio?.estimatedSize == Int64(3_300_000))
    }

    @Test func omitsUnrepresentableNumbersFromPickerLabelsAndEstimates() throws {
        let json = #"{"id":"x","title":"X","duration":1e30,"formats":["#
            + #"{"format_id":"a","acodec":"aac","vcodec":"none","filesize":5000000000000000000},"#
            + #"{"format_id":"v","height":1080,"fps":1e30,"vcodec":"avc1","acodec":"none","filesize":5000000000000000000}]}"#
        let metadata = try VideoMetadata.decode(Data(json.utf8))
        let height = try #require(QualityPlanner.options(for: metadata).first { $0.quality == .height(1080) })
        #expect(height.label == "1080p · H.264")
        #expect(height.estimatedSize == nil)
        #expect(MediaFormatting.clock(metadata.duration) == nil)
        #expect(VideoFormat(formatID: "bad", filesize: -1).approximateSize == nil)
    }

    @Test(arguments: [
        (DownloadQuality.height(1080), DownloadQuality.height(1080)),
        (.height(1200), .height(1080)),
        (.height(480), .height(360)),
        (.height(100), .height(144)),
        (.best, .best),
        (.audioOnly, .audioOnly),
    ])
    func defaultsToTheUsersPreferredQuality(preferred: DownloadQuality, expected: DownloadQuality) {
        let options = QualityPlanner.options(for: Fixtures.youtube)
        #expect(QualityPlanner.defaultOption(in: options, preferred: preferred)?.quality == expected)
    }

    @Test func fallsBackToBestWhenThereAreNoHeightsOrAudio() {
        let metadata = VideoMetadata(id: "x", title: "x", formats: [VideoFormat(formatID: "0", ext: "mp4")])
        let options = QualityPlanner.options(for: metadata)
        #expect(options.map(\.quality) == [.best])
        #expect(options.first?.label == "Best")
        #expect(QualityPlanner.defaultOption(in: options, preferred: .height(1080))?.quality == .best)
        #expect(QualityPlanner.defaultOption(in: options, preferred: .audioOnly)?.quality == .best)
    }

    @Test func qualityRawValuesRoundTrip() {
        for quality in DownloadQuality.settingsChoices {
            #expect(DownloadQuality(rawValue: quality.rawValue) == quality)
        }
        #expect(DownloadQuality(rawValue: "nonsense") == nil)
        #expect(DownloadQuality(rawValue: "-5") == nil)
        #expect(DownloadQuality.defaultQuality == .height(1080))
    }
}

@Suite struct VideoMetadataTests {
    @Test func decodesTheFieldsTheSheetNeedsAndSkipsBrokenFormats() throws {
        let metadata = Fixtures.youtube
        #expect(metadata.id == "abc123XYZ_-")
        #expect(metadata.title == "Synthetic Test Clip")
        #expect(metadata.duration == 212.5)
        #expect(metadata.thumbnail?.absoluteString == "https://i.example.invalid/vi/abc123XYZ_-/maxresdefault.webp")
        #expect(metadata.formats.count == 19)  // the format without an id is dropped
        let storyboard = try #require(metadata.formats.first { $0.formatID == "sb0" })
        #expect(!storyboard.hasVideo && !storyboard.hasAudio)
        let broken = try #require(metadata.formats.first { $0.formatID == "broken" })
        #expect(broken.height == nil)
    }

    @Test func rejectsPlaylists() {
        #expect(throws: VideoMetadata.DecodeError.playlist) {
            try VideoMetadata.decode(Data(#"{"_type": "playlist", "id": "PL1", "entries": []}"#.utf8))
        }
        #expect(throws: VideoMetadata.DecodeError.self) {
            try VideoMetadata.decode(Data("not json".utf8))
        }
    }

    @Test func classifiesCodecs() {
        #expect(VideoCodec(ytDlpCodec: "avc1.640028") == .h264)
        #expect(VideoCodec(ytDlpCodec: "h264") == .h264)
        #expect(VideoCodec(ytDlpCodec: "hev1.1.6.L93.B0") == .hevc)
        #expect(VideoCodec(ytDlpCodec: "vp09.00.40.08") == .vp9)
        #expect(VideoCodec(ytDlpCodec: "av01.0.08M.08") == .av1)
        #expect(VideoCodec(ytDlpCodec: "theora") == .other("theora"))
        #expect(VideoCodec(ytDlpCodec: nil) == .unknown)
        #expect(AudioCodec(ytDlpCodec: "mp4a.40.2") == .aac)
        #expect(AudioCodec(ytDlpCodec: nil, ext: "m4a") == .aac)
        #expect(AudioCodec(ytDlpCodec: "opus") == .opus)
    }
}

/// Offline contract tests through the checksum-verified pinned tools already installed on this Mac.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VIDCLIPX_PINNED_FIXTURES"] == "1"))
struct PinnedDownloadFixtureTests {
    @Test func selectorsAndLabelsAgreeWithPinnedYtDlp() async throws {
        let fixture = try await PinnedFixture()
        let rawAAC: [String: Any] = [
            "format_id": "raw-aac", "url": "https://example.invalid/raw.aac", "ext": "aac", "vcodec": "none", "acodec": "mp4a.40.2", "abr": 96, "filesize": 100,
        ]
        let opus: [String: Any] = [
            "format_id": "opus-audio", "url": "https://example.invalid/opus.webm", "ext": "webm", "vcodec": "none", "acodec": "opus", "abr": 170, "filesize": 200,
        ]
        let h264 = fixture.video("avc", codec: "avc1", height: 1080)
        let av1 = fixture.video("sdr-av1", codec: "av01", height: 2160)
        let hdr = fixture.video("hdr-vp9", codec: "vp9", height: 2160, dynamicRange: "HDR10")

        try fixture.write(formats: [rawAAC, opus, h264, av1, hdr])
        let metadata = try await fixture.select(FormatSelector.best)
        let options = QualityPlanner.options(for: metadata)
        let best = try #require(options.first)
        #expect(best.label == "Best · 2160p VP9 (needs preview proxy)")
        #expect(metadata.selectedFormats.first?.formatID == "hdr-vp9")
        let capped = try #require(options.first { $0.quality == .height(2160) })
        let streams = try await fixture.select(capped.formatSelector).selectedFormats
        #expect(streams.map(\.formatID) == ["avc", "raw-aac"])
        #expect(streams.first?.height == capped.predictedVideo?.height)
        #expect(capped.label == "2160p max · 1080p · H.264")

        let audio = try #require(options.last)
        #expect(try await fixture.select(audio.formatSelector).selectedFormats.map(\.formatID) == ["raw-aac"])
        #expect(audio.label == "Audio only · AAC")
        #expect(audio.estimatedSize == 100)

        let combinedH264 = fixture.video("avc-combined", codec: "avc1", height: 1080, audio: "mp4a.40.2")
        let combinedVP9 = fixture.video("vp9-combined", codec: "vp9", height: 1080, audio: "opus")
        try fixture.write(formats: [combinedH264, combinedVP9])
        let combinedOptions = QualityPlanner.options(for: try await fixture.select(FormatSelector.best))
        let height = try #require(combinedOptions.first { $0.quality == .height(1080) })
        let selected = try await fixture.select(height.formatSelector).selectedFormats
        #expect(selected.map(\.formatID) == ["avc-combined"])
        #expect(selected.first?.height == height.predictedVideo?.height)
        #expect(height.label == "1080p · H.264")
        #expect(combinedOptions.last?.extractAudio == true)
        #expect(combinedOptions.last?.label == "Audio only · AAC")
    }

    @Test func pinnedProcessReportsMergeAndExtractsCombinedAudioOffline() async throws {
        let fixture = try await PinnedFixture()
        let directory = fixture.directory.url
        let videoFile = directory.appending(path: "video.mp4")
        let audioFile = directory.appending(path: "audio.m4a")
        let combinedFile = directory.appending(path: "combined.mp4")
        let color = ["-f", "lavfi", "-i", "color=size=32x32:rate=10"]
        let tone = ["-f", "lavfi", "-i", "sine=frequency=1000"]
        func generate(_ sources: [String], _ codecs: [String], _ output: URL) async throws {
            _ = try await ProcessRunner.run(Command(
                fixture.paths.ffmpeg, ["-v", "error"] + sources + ["-t", "0.4"] + codecs + [output.path]
            ), timeout: .seconds(10))
        }
        try await generate(color, ["-c:v", "mpeg4"], videoFile)
        try await generate(tone, ["-c:a", "aac"], audioFile)
        try await generate(color + tone, ["-c:v", "mpeg4", "-c:a", "aac"], combinedFile)

        var video = fixture.video("video", codec: "mpeg4", height: 32)
        var combined = fixture.video("combined", codec: "mpeg4", height: 32, audio: "mp4a.40.2")
        video["url"] = videoFile.absoluteString
        combined["url"] = combinedFile.absoluteString
        let audio: [String: Any] = [
            "format_id": "audio", "url": audioFile.absoluteString, "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2",
        ]
        try fixture.write(formats: [video, audio])
        let wrapper = directory.appending(path: "offline-yt-dlp")
        try Data("""
        #!/bin/sh
        exec "$PINNED_YTDLP" --enable-file-urls --load-info-json "$INFO_JSON" "$@"
        """.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var tools = fixture.tools
        tools.ytDlp = wrapper
        let downloader = Downloader(tools: tools, environment: ProcessInfo.processInfo.environment.merging([
            "PINNED_YTDLP": fixture.paths.ytDlp.path,
            "INFO_JSON": fixture.info.path,
        ]) { _, value in value })
        let library = directory.appending(path: "$HOME library ", directoryHint: .isDirectory)
        var request = DownloadRequest(
            url: fixture.url, videoID: "fixture", title: ".Offline fixture",
            formatSelector: FormatSelector.forHeight(32), libraryFolder: library
        )
        let updates = Mutex<[DownloadProgress]>([])
        let merged = try await downloader.download(request) { update in updates.withLock { $0.append(update) } }
        #expect(updates.withLock { $0 }.contains { $0.stage == .processing(postprocessor: "Merger") })
        #expect(merged.deletingPathExtension().lastPathComponent == "Offline fixture [fixture]")
        #expect(["mp4", "mkv"].contains(merged.pathExtension))

        try fixture.write(formats: [combined])
        let metadata = try await fixture.select(FormatSelector.best, enableLocalFiles: true)
        let option = try #require(QualityPlanner.options(for: metadata).last)
        request.formatSelector = option.formatSelector
        request.extractAudio = option.extractAudio
        let extracted = try await downloader.download(request)
        let inspection = try await ProcessRunner.run(Command(fixture.paths.ffprobe, [
            "-v", "error", "-show_entries", "stream=codec_type", "-of", "csv=p=0", extracted.path,
        ]), timeout: .seconds(10))
        #expect(inspection.stdoutLines == ["audio"])
        #expect(LibraryScanner.scan(library).count == 2)
    }
}

private struct PinnedFixture {
    let directory: TemporaryDirectory
    let paths: ToolPaths
    let tools: YtDlpTools
    let url = URL(string: "https://example.invalid/offline")!
    var info: URL { directory.url.appending(path: "fixture.json") }

    init() async throws {
        directory = try TemporaryDirectory()
        let manager = ToolManager(manifest: try ToolManifest.bundled(), root: ToolManager.defaultRoot)
        let statuses = await manager.statuses(deep: true)
        for id in ToolID.allCases {
            guard case .installed? = statuses[id] else {
                Issue.record("Pinned tool failed validation: \(id)")
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        paths = try #require(await manager.installedPaths())
        tools = try YtDlpTools.managed(paths, cachesRoot: directory.url.appending(path: "cache"))
    }

    func video(
        _ id: String, codec: String, height: Int, audio: String = "none", dynamicRange: String = "SDR"
    ) -> [String: Any] {
        [
            "format_id": id, "url": "https://example.invalid/\(id).mp4", "ext": "mp4",
            "height": height, "width": height * 16 / 9, "fps": 30, "dynamic_range": dynamicRange,
            "vcodec": codec, "acodec": audio,
        ]
    }

    func write(formats: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "fixture", "title": "Fixture", "formats": formats, "extractor": "generic",
            "extractor_key": "Generic", "webpage_url": url.absoluteString,
        ])
        try data.write(to: info)
    }

    func select(_ selector: String, enableLocalFiles: Bool = false) async throws -> VideoMetadata {
        var arguments = YtDlpArguments.common(tools) + [
            "--simulate", "--load-info-json", info.path, "--format", selector, "-J",
        ]
        if enableLocalFiles { arguments.append("--enable-file-urls") }
        let result = try await ProcessRunner.run(Command(paths.ytDlp, arguments), timeout: .seconds(10))
        return try VideoMetadata.decode(Data(result.stdout.utf8))
    }
}
