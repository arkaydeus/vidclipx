import Foundation
import Testing
@testable import VidClipXCore

@Suite struct FormatSelectorTests {
    @Test func heightSelectorPrefersH264ThenHEVCThenAnythingWithM4AAudioFirst() {
        let selector = FormatSelector.forHeight(1080)
        let alternatives = selector.split(separator: "/").map(String.init)
        let h264 = "[vcodec~='^(avc|h264)']"
        let hevc = "[vcodec~='^(hvc1|hev1|hevc|h265)']"
        #expect(alternatives == [
            "bv*[height=1080]\(h264)+ba[ext=m4a]",
            "bv*[height=1080]\(h264)+ba",
            "bv*[height=1080]\(hevc)+ba[ext=m4a]",
            "bv*[height=1080]\(hevc)+ba",
            "bv*[height=1080]+ba[ext=m4a]",
            "bv*[height=1080]+ba",
            "bv*[height<=1080]\(h264)+ba[ext=m4a]",
            "bv*[height<=1080]\(h264)+ba",
            "bv*[height<=1080]\(hevc)+ba[ext=m4a]",
            "bv*[height<=1080]\(hevc)+ba",
            "bv*[height<=1080]+ba[ext=m4a]",
            "bv*[height<=1080]+ba",
            "b[height<=1080]",
            "b",
        ])
    }

    /// The spec's shape (`bv*[height<=H][vcodec^=avc1]+ba[ext=m4a] / … hvc1 … / bv*[height<=H]+ba / b`)
    /// must appear in order, so a format change between metadata and download still degrades well.
    @Test func containsTheSpecFallbackChainInOrder() {
        let selector = FormatSelector.forHeight(720)
        let order = [
            "bv*[height<=720][vcodec~='^(avc|h264)']+ba[ext=m4a]",
            "bv*[height<=720][vcodec~='^(hvc1|hev1|hevc|h265)']+ba",
            "bv*[height<=720]+ba/b[height<=720]/b",
        ].map { selector.range(of: $0)?.lowerBound }
        #expect(order.allSatisfy { $0 != nil })
        #expect(order.compactMap { $0 } == order.compactMap { $0 }.sorted())
        #expect(selector.hasSuffix("/bv*[height<=720]+ba/b[height<=720]/b"))
        #expect(!selector.contains("1080"))
    }

    @Test func audioAndBestSelectors() {
        #expect(FormatSelector.selector(for: .audioOnly) == "ba[ext=m4a]/ba[acodec^=mp4a]/ba")
        #expect(FormatSelector.selector(for: .best) == "bv*+ba/b")
        #expect(FormatSelector.selector(for: .height(480)) == FormatSelector.forHeight(480))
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
            "2160p · AV1 (needs preview proxy)",
            "1440p · VP9 (needs preview proxy)",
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
        #expect(options.map(\.label) == ["Best · 1080p60 H.264", "1080p60 · H.264"])
    }

    @Test func estimatesSizeFromVideoPlusAudio() {
        let option = QualityPlanner.options(for: Fixtures.youtube).first { $0.quality == .height(1080) }
        #expect(option?.estimatedSize == Int64(103_300_000))
        let audio = QualityPlanner.options(for: Fixtures.youtube).last
        #expect(audio?.estimatedSize == Int64(3_300_000))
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
