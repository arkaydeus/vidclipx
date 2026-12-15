import CoreMedia
import Foundation
import Testing
@testable import VidClipXCore

@Suite struct RationalTimeTests {
    @Test func storesTimesInLowestTerms() {
        let time = RationalTime(value: 6144, timescale: 12288)
        #expect(time.value == 1)
        #expect(time.timescale == 2)
        #expect(time == RationalTime(value: 500, timescale: 1000))
        #expect(RationalTime(value: 3, timescale: -4) == RationalTime(value: -3, timescale: 4))
    }

    @Test(arguments: [
        #"{"value":-9223372036854775808,"timescale":-1}"#,
        #"{"value":1,"timescale":-2147483648}"#,
        #"{"value":3,"timescale":0}"#,
    ])
    func rejectsMalformedEncodedTimes(json: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(RationalTime.self, from: Data(json.utf8))
        }
    }

    @Test func decodingFrameRatesValidatesAndReduces() throws {
        let decoder = JSONDecoder()
        for components in [(24, 0), (0, 1), (-1, 1), (24, -2)] {
            let json = #"{"numerator":\#(components.0),"denominator":\#(components.1)}"#
            #expect(throws: DecodingError.self) { try decoder.decode(FrameRate.self, from: Data(json.utf8)) }
        }
        let json = Data(#"{"numerator":48,"denominator":2}"#.utf8)
        #expect(try decoder.decode(FrameRate.self, from: json) == FrameRate("24"))
    }

    @Test func comparesExactlyWithoutFloatingPoint() {
        let a = RationalTime(value: 1001, timescale: 30000)
        let b = RationalTime(value: 1, timescale: 30)
        #expect(b < a)
        #expect(RationalTime(value: .max / 2, timescale: 7) > RationalTime(value: .max / 2, timescale: 9))
    }

    @Test func parsesFfprobeDecimalSecondsExactly() {
        #expect(RationalTime(decimalSeconds: "2.000000") == RationalTime(value: 2, timescale: 1))
        #expect(RationalTime(decimalSeconds: "12.345") == RationalTime(value: 12345, timescale: 1000))
        #expect(RationalTime(decimalSeconds: "0.041667") == RationalTime(value: 41667, timescale: 1_000_000))
        #expect(RationalTime(decimalSeconds: "-0.5") == RationalTime(value: -1, timescale: 2))
        #expect(RationalTime(decimalSeconds: "7") == RationalTime(value: 7, timescale: 1))
        for invalid in ["", "N/A", "1.2.3", "abc", ".", "1e3"] {
            #expect(RationalTime(decimalSeconds: invalid) == nil, "\(invalid)")
        }
    }

    @Test func convertsToAndFromCMTime() throws {
        let time = RationalTime(value: 1001, timescale: 30000)
        #expect(time.cmTime == CMTime(value: 1001, timescale: 30000))
        #expect(try #require(RationalTime(CMTime(value: 2002, timescale: 60000))) == time)
        #expect(RationalTime(.invalid) == nil)
        #expect(RationalTime(.positiveInfinity) == nil)
    }

    @Test func parsesFrameRates() throws {
        let ntsc = try #require(FrameRate("30000/1001"))
        #expect(ntsc.frameDuration == RationalTime(value: 1001, timescale: 30000))
        #expect(ntsc.displayString == "29.97 fps")
        #expect(FrameRate("25")?.frameDuration == RationalTime(value: 1, timescale: 25))
        #expect(FrameRate("48/2") == FrameRate(numerator: 24, denominator: 1))
        #expect(FrameRate("0/0") == nil)
        #expect(FrameRate("24/0") == nil)
        #expect(FrameRate("x") == nil)
    }
}

@Suite struct FrameGridTests {
    let grid24 = FrameGrid(rate: FrameRate(numerator: 24, denominator: 1)!, frameCount: 48)
    let gridNTSC = FrameGrid(rate: FrameRate(numerator: 30000, denominator: 1001)!)

    @Test func frameStartsAreExactMultiplesOfTheFrameDuration() {
        #expect(grid24.time(ofFrame: 12) == RationalTime(value: 1, timescale: 2))
        #expect(gridNTSC.time(ofFrame: 30) == RationalTime(value: 1001, timescale: 1000))
    }

    @Test func seeksTargetTheMiddleOfTheFrame() {
        #expect(grid24.seekTime(forFrame: 0) == RationalTime(value: 1, timescale: 48))
        #expect(grid24.frame(at: grid24.seekTime(forFrame: 37)) == 37)
        for frame: Int64 in [0, 1, 29, 30, 1799, 107_892] {
            #expect(gridNTSC.frame(at: gridNTSC.seekTime(forFrame: frame)) == frame)
            #expect(gridNTSC.frame(at: gridNTSC.time(ofFrame: frame)) == frame)
        }
    }

    @Test func clockWaitsForActualPresentationBoundaries() {
        #expect(grid24.frame(at: RationalTime(value: 39, timescale: 1000)) == 0)
        #expect(grid24.frame(at: RationalTime(value: -5, timescale: 1)) == 0)
        let times = [0, 100, 900].map { RationalTime(value: $0, timescale: 1000) }
        let grid = FrameGrid(rate: FrameRate("3")!, presentationTimes: times, videoEnd: RationalTime(value: 1, timescale: 1))
        #expect(grid.lastFrame(duration: nil) == 2)
        for frame in Int64(0)...2 {
            #expect(grid.time(ofFrame: frame) == times[Int(frame)])
            #expect(grid.frame(at: grid.seekTime(forFrame: frame)) == frame)
        }
        #expect(grid.frame(at: RationalTime(value: 899, timescale: 1000)) == 1)
        #expect(Filmstrip.frame(forTileAt: 0.85, step: 1, grid: grid, lastFrame: 2) == 1)
        #expect(Filmstrip.frame(forTileAt: 0.95, step: 1, grid: grid, lastFrame: 2) == 2)
    }

    @Test func endSeekStaysInsideShortFinalIntervals() {
        let grid = FrameGrid(rate: FrameRate("30")!)
        for (milliseconds, lastFrame): (Int64, Int64) in [(999, 29), (1000, 29), (1001, 30)] {
            let duration = RationalTime(value: milliseconds, timescale: 1000)
            #expect(grid.lastFrame(duration: duration) == lastFrame)
            let target = grid.seekTime(forFrame: lastFrame, before: duration)
            #expect(target < duration)
            #expect(grid.frame(at: target) == lastFrame)
        }
    }

    @Test func lastFrameUsesFrameCountThenDuration() {
        #expect(grid24.lastFrame(duration: nil) == 47)
        let unknown = FrameGrid(rate: FrameRate(numerator: 24, denominator: 1)!)
        #expect(unknown.lastFrame(duration: RationalTime(value: 2, timescale: 1)) == 47)
        #expect(unknown.lastFrame(duration: nil) == 0)
    }

    @Test func stepsWholeSecondsOnTheGrid() {
        #expect(grid24.frame(10, offsetBySeconds: 1) == 34)
        #expect(grid24.frame(10, offsetBySeconds: -1) == 0)
        #expect(gridNTSC.frame(0, offsetBySeconds: 1) == 29)
        #expect(gridNTSC.frame(0, offsetBySeconds: 10) == 299)  // 299.7 frames in
        #expect(gridNTSC.frame(300, offsetBySeconds: -10) == 0)
    }

    @Test func snapsToTheStartOfTheContainingFrame() {
        #expect(grid24.snap(RationalTime(value: 13, timescale: 24 * 2)) == RationalTime(value: 6, timescale: 24))
    }
}


@Suite struct MediaProbeTests {
    @Test func streamDurationReducesBeforeCheckingForOverflow() {
        var stream = MediaProbe.Stream(index: 0, codecType: "video", codecName: "h264", timeBase: "2/3")
        stream.durationTS = .max
        #expect(MediaInfo(probe: MediaProbe(streams: [stream], format: nil)).duration == nil)
        stream.durationTS = Int64.max - 1 // Divisible by three.
        let reduced = RationalTime(value: ((Int64.max - 1) / 3) * 2, timescale: 1)
        #expect(MediaInfo(probe: MediaProbe(streams: [stream], format: nil)).duration == reduced)
    }

    static let vp9WebM = """
    {"streams":[
      {"index":0,"codec_name":"vp9","codec_type":"video","codec_tag_string":"[0][0][0][0]","profile":"Profile 0",
       "width":3840,"height":2160,"pix_fmt":"yuv420p","r_frame_rate":"30000/1001","avg_frame_rate":"30000/1001",
       "time_base":"1/1000","start_pts":7,"disposition":{"default":1,"attached_pic":0}},
      {"index":1,"codec_name":"opus","codec_type":"audio","sample_rate":"48000","channels":2,"channel_layout":"stereo",
       "r_frame_rate":"0/0","avg_frame_rate":"0/0","time_base":"1/1000","start_pts":0}
    ],"format":{"format_name":"matroska,webm","duration":"212.534000","size":"1234567","bit_rate":"4000000","start_time":"0.000000"}}
    """

    @Test func decodesStreamsFrameRateAndDuration() throws {
        let info = MediaInfo(probe: try MediaProbe.decode(Data(Self.vp9WebM.utf8)))
        #expect(info.container == .matroska)
        let video = try #require(info.video)
        #expect(video.codec == "vp9")
        #expect(video.width == 3840)
        #expect(video.frameRate == FrameRate(numerator: 30000, denominator: 1001))
        #expect(video.timeBase == RationalTime(value: 1, timescale: 1000))
        #expect(info.audio?.codec == "opus")
        #expect(info.audio?.sampleRate == 48000)
        #expect(info.duration == RationalTime(value: 212_534, timescale: 1000))
    }

    @Test func ignoresCoverArtWhenPickingTheVideoStream() throws {
        let json = """
        {"streams":[
          {"index":0,"codec_name":"mp3","codec_type":"audio","sample_rate":"44100","channels":2},
          {"index":1,"codec_name":"mjpeg","codec_type":"video","width":500,"height":500,"disposition":{"attached_pic":1}}
        ],"format":{"format_name":"mp3","duration":"10.0"}}
        """
        let info = MediaInfo(probe: try MediaProbe.decode(Data(json.utf8)))
        #expect(info.video == nil)
        #expect(info.audio?.codec == "mp3")
        #expect(info.container == .appleAudio)
        #expect(try IngestPlanner.plan(for: info) == .direct)
    }

    @Test func prefersTheBaseRateUnlessTheAverageDisagrees() {
        #expect(MediaInfo.frameRate(r: "24/1", average: "2399/100") == FrameRate("24/1"))
        #expect(MediaInfo.frameRate(r: "60/1", average: "30/1") == FrameRate("30/1"))
        #expect(MediaInfo.frameRate(r: "0/0", average: "25/1") == FrameRate("25/1"))
        #expect(MediaInfo.frameRate(r: "30/1", average: "0/0") == FrameRate("30/1"))
        #expect(MediaInfo.frameRate(r: "90000/1", average: nil) == nil)
        #expect(MediaInfo.frameRate(r: nil, average: nil) == nil)
    }

    @Test func fallsBackToTheVideoStreamDurationWhenTheFormatHasNone() throws {
        let json = """
        {"streams":[{"index":0,"codec_name":"h264","codec_type":"video","time_base":"1/90000","duration_ts":180000,
          "r_frame_rate":"25/1","avg_frame_rate":"25/1"}],"format":{"format_name":"mpegts"}}
        """
        let info = MediaInfo(probe: try MediaProbe.decode(Data(json.utf8)))
        #expect(info.duration == RationalTime(value: 2, timescale: 1))
        #expect(info.container == .other)
    }

    @Test func rejectsMalformedJSON() {
        #expect(throws: IngestError.self) { try MediaProbe.decode(Data("not json".utf8)) }
    }

    @Test func recordsRoundTripThroughJSON() throws {
        let info = MediaInfo(probe: try MediaProbe.decode(Data(Self.vp9WebM.utf8)))
        let record = IngestRecord(
            fingerprint: SourceFingerprint(path: "/a.webm", size: 1, modifiedSeconds: 2, modifiedNanoseconds: 3),
            info: info, plan: try IngestPlanner.plan(for: info),
            keyframes: KeyframeIndex(streamIndex: 0, timeBase: RationalTime(value: 1, timescale: 1000), keyframePTS: [0, 500], packetCount: 24)
        )
        let decoded = try JSONDecoder().decode(IngestRecord.self, from: try JSONEncoder().encode(record))
        #expect(decoded == record)
    }
}

@Suite struct IngestPlannerTests {
    func info(
        format: String, video: String? = nil, tag: String? = nil, audio: String? = nil,
        width: Int = 1920, height: Int = 1080
    ) -> MediaInfo {
        var streams: [MediaProbe.Stream] = []
        if let video {
            streams.append(MediaProbe.Stream(
                index: 0, codecType: "video", codecName: video, codecTagString: tag, width: width, height: height,
                rFrameRate: "30/1", avgFrameRate: "30/1", timeBase: "1/15360"
            ))
        }
        if let audio {
            streams.append(MediaProbe.Stream(index: streams.count, codecType: "audio", codecName: audio, sampleRate: "48000", channels: 2))
        }
        return MediaInfo(probe: MediaProbe(streams: streams, format: .init(formatName: format, duration: "10.0")))
    }

    static let mp4 = "mov,mp4,m4a,3gp,3g2,mj2"
    static let mkv = "matroska,webm"

    @Test func appleCodecsInMP4OrMOVPlayDirectly() throws {
        #expect(try IngestPlanner.plan(for: info(format: Self.mp4, video: "h264", tag: "avc1", audio: "aac")) == .direct)
        #expect(try IngestPlanner.plan(for: info(format: Self.mp4, video: "hevc", tag: "hvc1", audio: "aac")) == .direct)
        #expect(try IngestPlanner.plan(for: info(format: Self.mp4, video: "h264", tag: "avc1")) == .direct)
        #expect(try IngestPlanner.plan(for: info(format: Self.mp4, audio: "aac")) == .direct)
    }

    @Test func appleCodecsInMatroskaAreRemuxed() throws {
        let h264 = try IngestPlanner.plan(for: info(format: Self.mkv, video: "h264", audio: "opus"))
        #expect(h264 == IngestPlan(kind: .remux, video: .copy(retagHVC1: false), audio: .encodeAAC))
        let hevc = try IngestPlanner.plan(for: info(format: Self.mkv, video: "hevc", audio: "aac"))
        #expect(hevc == IngestPlan(kind: .remux, video: .copy(retagHVC1: true), audio: .copy))
    }

    @Test func quickTimeAudioUsesOriginalPlayabilityWithMP4Fallback() throws {
        let hev1 = info(format: Self.mp4, video: "hevc", tag: "hev1", audio: "aac")
        #expect(try IngestPlanner.plan(for: hev1) == .direct)
        #expect(IngestPlanner.fallback(for: hev1) == IngestPlan(kind: .remux, video: .copy(retagHVC1: true), audio: .copy))
        for codec in ["pcm_s16le", "opus"] {
            let source = info(format: Self.mp4, video: "h264", tag: "avc1", audio: codec)
            #expect(try IngestPlanner.plan(for: source) == .direct)
            #expect(IngestPlanner.fallback(for: source) == IngestPlan(kind: .remux, video: .copy(retagHVC1: false), audio: .encodeAAC))
        }
    }

    @Test func otherVideoCodecsGetAnH264Proxy() throws {
        for codec in ["vp9", "av1", "vp8", "mpeg4", "prores"] {
            let plan = try IngestPlanner.plan(for: info(format: Self.mkv, video: codec, audio: "opus"))
            #expect(plan == IngestPlan(kind: .proxy, video: .encodeH264, audio: .encodeAAC), "\(codec)")
        }
        let av1MP4 = try IngestPlanner.plan(for: info(format: Self.mp4, video: "av1", tag: "av01", audio: "aac"))
        #expect(av1MP4 == IngestPlan(kind: .proxy, video: .encodeH264, audio: .copy))
    }

    @Test func audioOnlySourcesPlayDirectlyOrGetAnAACPreview() throws {
        #expect(try IngestPlanner.plan(for: info(format: "mp3", audio: "mp3")) == .direct)
        #expect(try IngestPlanner.plan(for: info(format: "wav", audio: "pcm_s16le")) == .direct)
        #expect(try IngestPlanner.plan(for: info(format: Self.mkv, audio: "opus")) == IngestPlan(kind: .proxy, audio: .encodeAAC))
        #expect(try IngestPlanner.plan(for: info(format: "flac", audio: "flac")) == IngestPlan(kind: .proxy, audio: .encodeAAC))
        #expect(try IngestPlanner.plan(for: info(format: Self.mkv, audio: "aac")) == IngestPlan(kind: .remux, audio: .copy))
    }

    @Test func filesWithoutAudioOrVideoAreRejected() {
        #expect(throws: IngestError.noPlayableStreams) { try IngestPlanner.plan(for: info(format: Self.mkv)) }
    }

    @Test func remuxArgumentsCopyVideoAndRetagHEVC() throws {
        let source = URL(filePath: "/in/clip.mkv")
        let output = URL(filePath: "/cache/preview.mp4")
        let hevc = info(format: Self.mkv, video: "hevc", audio: "opus")
        let arguments = IngestPlanner.ffmpegArguments(plan: try IngestPlanner.plan(for: hevc), info: hevc, source: source, output: output)
        #expect(arguments.adjacent("-i", "/in/clip.mkv"))
        #expect(arguments.adjacent("-c:v", "copy"))
        #expect(arguments.adjacent("-tag:v", "hvc1"))
        #expect(arguments.adjacent("-c:a", "aac_at"))
        #expect(arguments.adjacent("-progress", "pipe:1"))
        #expect(arguments.suffix(3) == ["-f", "mp4", "/cache/preview.mp4"])
        #expect(!arguments.contains("h264_videotoolbox"))
    }

    @Test func proxyArgumentsUseVideoToolboxAndKeepTheFrameGrid() throws {
        let vp9 = info(format: Self.mkv, video: "vp9", audio: "aac", width: 3840, height: 2160)
        let arguments = IngestPlanner.ffmpegArguments(
            plan: try IngestPlanner.plan(for: vp9), info: vp9, source: URL(filePath: "/a.webm"), output: URL(filePath: "/b.mp4")
        )
        #expect(arguments.adjacent("-c:v", "h264_videotoolbox"))
        #expect(arguments.adjacent("-fps_mode", "passthrough"))
        #expect(arguments.adjacent("-vf", "scale=1920:1080"))
        #expect(arguments.adjacent("-g", "15"))
        #expect(arguments.adjacent("-c:a", "copy"))
    }

    @Test func proxiesOnlyScaleDown() {
        #expect(IngestPlanner.proxySize(width: 1920, height: 1080) == nil)
        #expect(IngestPlanner.proxySize(width: 1080, height: 1920) == nil)
        #expect(IngestPlanner.proxySize(width: 3840, height: 2160)! == (1920, 1080))
        #expect(IngestPlanner.proxySize(width: 2160, height: 3840)! == (1080, 1920))
        #expect(IngestPlanner.proxySize(width: 4096, height: 2160)! == (1920, 1012))
        #expect(IngestPlanner.proxySize(width: 641, height: 361)! == (642, 362))
        #expect(IngestPlanner.proxySize(width: nil, height: 100) == nil)
    }

    @Test func fallbackRemuxesAppleCodecsAndProxiesTheRest() {
        #expect(IngestPlanner.fallback(for: info(format: Self.mp4, video: "h264", audio: "aac"))
            == IngestPlan(kind: .remux, video: .copy(retagHVC1: false), audio: .copy))
        #expect(IngestPlanner.fallback(for: info(format: Self.mp4, audio: "aac")) == IngestPlan(kind: .remux, audio: .copy))
    }
}

@Suite struct KeyframeIndexTests {
    @Test func sortedDuplicatePacketsKeepOneKeyframeAndThePresentationOrigin() {
        var builder = KeyframeIndex.Builder()
        builder.add(line: "pts=8|dts=7|flags=K_D")
        builder.add(line: "pts=10|dts=8|flags=K__")
        builder.add(line: "pts=10|dts=9|flags=K__")
        let index = builder.build(streamIndex: 0, timeBase: RationalTime(value: 1, timescale: 10))
        #expect(index.firstPresentationPTS == 10)
        #expect(index.presentationPTS == [10])
        #expect(index.keyframePTS == [8, 10])
        #expect(index.packetCount == 3)
    }

    @Test func collectsKeyframesFromPacketFlags() {
        var builder = KeyframeIndex.Builder()
        for line in [
            "pts=0|dts=-1024|flags=K__", "pts=2048|dts=-512|flags=___", "pts=1024|dts=0|flags=___",
            "pts=6144|dts=5120|flags=K__", "pts=N/A|dts=12288|flags=K_", "", "garbage",
            "pts=7168|dts=6144|flags=__D",
        ] {
            builder.add(line: line)
        }
        let index = builder.build(streamIndex: 0, timeBase: RationalTime(value: 1, timescale: 12288))
        #expect(index.keyframePTS == [0, 6144, 12288])
        #expect(index.presentationPTS == [0, 1024, 2048, 6144])
        #expect(index.packetCount == 6)
        #expect(index.times == [.zero, RationalTime(value: 1, timescale: 2), RationalTime(value: 1, timescale: 1)])
        #expect(builder.latestPTS == 12288)
    }

    @Test func sortsOutOfOrderKeyframes() {
        var builder = KeyframeIndex.Builder()
        for pts in [500, 0, 1000, 500] { builder.add(line: "pts=\(pts)|flags=K__") }
        #expect(builder.build(streamIndex: 1, timeBase: RationalTime(value: 1, timescale: 1000)).keyframePTS == [0, 500, 1000])
    }

    @Test func findsTheSurroundingKeyframes() {
        let index = KeyframeIndex(streamIndex: 0, timeBase: RationalTime(value: 1, timescale: 1000), keyframePTS: [0, 500, 1000], packetCount: 36)
        let half = RationalTime(value: 1, timescale: 2)
        #expect(index.keyframe(atOrBefore: RationalTime(value: 7, timescale: 10)) == half)
        #expect(index.keyframe(atOrBefore: half) == half)
        #expect(index.keyframe(atOrAfter: RationalTime(value: 6, timescale: 10)) == RationalTime(value: 1, timescale: 1))
        #expect(index.keyframe(atOrAfter: RationalTime(value: 2, timescale: 1)) == nil)
        #expect(index.keyframe(atOrBefore: RationalTime(value: -1, timescale: 1)) == nil)
    }
}

@Suite struct FFmpegProgressTests {
    private func feed(_ progress: inout FFmpegProgress, _ line: String) -> Bool { progress.feed(line) }

    @Test func readsOutTimeAndEnd() {
        var progress = FFmpegProgress()
        let duration = RationalTime(value: 4, timescale: 1)
        #expect(progress.fraction(of: duration) == nil)
        #expect(!feed(&progress, "frame=12"))
        #expect(!feed(&progress, "out_time_us=N/A"))
        #expect(feed(&progress, "out_time_us=1000000"))
        #expect(progress.fraction(of: duration) == 0.25)
        #expect(feed(&progress, "out_time_ms=3000000"))
        #expect(progress.fraction(of: duration) == 0.75)
        #expect(progress.fraction(of: nil) == nil)
        #expect(!feed(&progress, "progress=continue"))
        #expect(feed(&progress, "progress=end"))
        #expect(progress.fraction(of: nil) == 1)
    }
}

@Suite struct MediaCacheTests {
    @Test func liveSourceChecksIncludeSubsecondTimesAndFileIdentity() {
        let opened = SourceFingerprint(path: "/a.mp4", size: 1, modifiedSeconds: 2, modifiedNanoseconds: 3)
        var current = opened
        current.changedSeconds = 4
        current.changedNanoseconds = 5
        #expect(opened.isSameContent(as: current))
        current.modifiedNanoseconds += 1
        #expect(!opened.isSameContent(as: current))
        current = opened
        current.size += 1
        #expect(!opened.isSameContent(as: current))
        current = opened
        current.path = "/b.mp4"
        #expect(!opened.isSameContent(as: current))
        current = opened
        current.device = 1
        #expect(!opened.isSameContent(as: current))
    }

    // Exercise the final check without requiring the managed tools. The playability check
    // runs after cache lookup and just before ingest returns the cached record.
    @Test(arguments: [false, true])
    func cachedIngestAcceptsOnlyMetadataChanges(changeModificationDate: Bool) async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "clip.mp4")
        try Data("source".utf8).write(to: file)
        let opened = try SourceFingerprint.of(file)
        let cache = MediaCache(root: directory.url.appending(path: "cache"))
        let entry = cache.entry(for: opened)
        try entry.create()
        try IngestRecord(fingerprint: opened, info: exportInfo(), plan: .direct, keyframes: .empty)
            .write(to: entry.recordURL)
        let unused = directory.url.appending(path: "unused")
        let ingestor = MediaIngestor(ffmpeg: unused, ffprobe: unused, cache: cache) { url in
            let attributes: [FileAttributeKey: Any] = changeModificationDate
                ? [.modificationDate: Date(timeIntervalSince1970: 1_000_000)] : [.posixPermissions: 0o400]
            return (try? FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)) != nil
        }
        if changeModificationDate {
            await #expect(throws: IngestError.sourceChanged) { try await ingestor.ingest(file) }
        } else {
            #expect(try await ingestor.ingest(file).reusedRecord)
        }
        #expect(try SourceFingerprint.of(file) != opened)
    }

    /// A permission or extended attribute change between sessions keeps the cached record,
    /// which is returned with the current fingerprint.
    @Test func metadataChangesBetweenSessionsReuseTheCache() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "clip.mp4")
        try Data("source".utf8).write(to: file)
        let opened = try SourceFingerprint.of(file)
        let cache = MediaCache(root: directory.url.appending(path: "cache"))
        let entry = cache.entry(for: opened)
        try entry.create()
        try IngestRecord(fingerprint: opened, info: exportInfo(), plan: .direct, keyframes: .empty)
            .write(to: entry.recordURL)
        #expect(setxattr(file.path, "com.vidclipx.test", "1", 1, 0, 0) == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        let current = try SourceFingerprint.of(file)
        try #require(current != opened)
        #expect(current.cacheKey == opened.cacheKey)
        let unused = directory.url.appending(path: "unused")
        let ingestor = MediaIngestor(ffmpeg: unused, ffprobe: unused, cache: cache) { _ in true }
        let media = try await ingestor.ingest(file)
        #expect(media.reusedRecord)
        #expect(media.cache == entry)
        #expect(media.record.fingerprint == current)
    }

    @Test func keysChangeWithSizeAndModificationTime() throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "clip.mkv")
        try Data("one".utf8).write(to: file)
        let first = try SourceFingerprint.of(file)
        #expect(try SourceFingerprint.of(file).cacheKey == first.cacheKey)

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        let touched = try SourceFingerprint.of(file)
        #expect(touched.cacheKey != first.cacheKey)
        #expect(touched.pathKey == first.pathKey)

        try Data("longer".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        let longer = try SourceFingerprint.of(file)
        #expect(longer.cacheKey != touched.cacheKey)

        // Permissions change ctime only; the key stays.
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        #expect(try SourceFingerprint.of(file).cacheKey == longer.cacheKey)
    }

    @Test func resolvesSymlinksSoBothPathsShareACacheEntry() throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "clip.mp4")
        try Data("x".utf8).write(to: file)
        let link = directory.url.appending(path: "link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(try SourceFingerprint.of(link) == SourceFingerprint.of(file))
        #expect(throws: IngestError.self) { try SourceFingerprint.of(directory.url.appending(path: "missing.mp4")) }
        #expect(throws: IngestError.self) { try SourceFingerprint.of(directory.url) }
    }

    @Test func removesOnlyStaleVersionsOfTheSamePath() throws {
        let directory = try TemporaryDirectory()
        let cache = MediaCache(root: directory.url.appending(path: "media"))
        let old = SourceFingerprint(path: "/a.mkv", size: 1, modifiedSeconds: 1, modifiedNanoseconds: 0)
        let new = SourceFingerprint(path: "/a.mkv", size: 2, modifiedSeconds: 2, modifiedNanoseconds: 0)
        let other = SourceFingerprint(path: "/b.mkv", size: 1, modifiedSeconds: 1, modifiedNanoseconds: 0)
        for fingerprint in [old, new, other] { try cache.entry(for: fingerprint).create() }
        cache.removeStaleVersions(of: new)
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: cache.entry(for: old).directory.path))
        #expect(fm.fileExists(atPath: cache.entry(for: new).directory.path))
        #expect(fm.fileExists(atPath: cache.entry(for: other).directory.path))
    }

    @Test func pruningKeepsEntriesThatAreStillBeingWritten() throws {
        let directory = try TemporaryDirectory()
        let cache = MediaCache(root: directory.url.appending(path: "media"))
        let old = SourceFingerprint(path: "/a.mkv", size: 1, modifiedSeconds: 1, modifiedNanoseconds: 0)
        let staging = SourceFingerprint(path: "/a.mkv", size: 3, modifiedSeconds: 3, modifiedNanoseconds: 0)
        let new = SourceFingerprint(path: "/a.mkv", size: 2, modifiedSeconds: 2, modifiedNanoseconds: 0)
        for fingerprint in [old, staging, new] { try cache.entry(for: fingerprint).create() }
        cache.removeStaleVersions(of: new, keeping: [cache.entry(for: staging).directory.lastPathComponent])
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: cache.entry(for: old).directory.path))
        #expect(fm.fileExists(atPath: cache.entry(for: staging).directory.path))
        #expect(fm.fileExists(atPath: cache.entry(for: new).directory.path))
    }
}

@Suite struct WaveformPeaksTests {
    @Test func sparseTimestampsAndOverflowDeclineWithoutAllocatingTheGap() {
        for timestamp in [1_000_000_000, Int.max] {
            var accumulator = PeakAccumulator(samplesPerPeak: 4, channels: 1)
            accumulator.add([0.5])
            accumulator.add([1], startingAt: timestamp)
            #expect(accumulator.exceededCapacity)
            #expect(accumulator.peaks == [128])
        }
    }

    @Test func preservesGapsAndMergesBuffersSharingABucket() {
        var peaks = PeakAccumulator(samplesPerPeak: 2, channels: 1)
        peaks.add([0.5, 0.5, 1], startingAt: 4)
        peaks.add([0.25, 0.25], startingAt: 7)
        #expect(peaks.finish() == [0, 0, 128, 255, 64])
    }

    @Test func accumulatesTheLoudestSampleOfEachBucketAcrossChannels() {
        var accumulator = PeakAccumulator(samplesPerPeak: 2, channels: 2)
        // Frames: (0.1, -0.5) (0.2, 0) | (1.5, 0) (0, 0) | (-0.25, 0)
        accumulator.add([0.1, -0.5, 0.2, 0])
        accumulator.add([1.5, 0, 0, 0, -0.25, 0])
        #expect(accumulator.finish() == [128, 255, 64])
    }

    @Test func encodesAndDecodes() throws {
        let peaks = WaveformPeaks(sampleRate: 48000, samplesPerPeak: 240, peaks: [0, 12, 255, 7])
        let decoded = try #require(WaveformPeaks.decode(peaks.encoded()))
        #expect(decoded == peaks)
        #expect(decoded.secondsPerPeak == 0.005)
        #expect(WaveformPeaks.decode(Data("VCXPEAK1".utf8)) == nil)
        var truncated = peaks.encoded()
        truncated.removeLast()
        #expect(WaveformPeaks.decode(truncated) == nil)
    }

    @Test func reportsTheLoudestPeakInATimeRange() {
        let peaks = WaveformPeaks(sampleRate: 100, samplesPerPeak: 10, peaks: [10, 20, 255, 0, 51])
        #expect(peaks.maxPeak(from: 0, to: 0.2) == Float(20) / 255)
        #expect(peaks.maxPeak(from: 0.15, to: 0.25) == 1)
        #expect(peaks.maxPeak(from: 0.4, to: 9) == 0.2)
        #expect(peaks.maxPeak(from: 1, to: 2) == 0)
    }
}

@Suite struct TransportTests {
    @Test func shuttleStopsIncreasingAtTheReportedForwardLimit() {
        var shuttle = Shuttle()
        let rates = (0..<5).map { _ in
            shuttle.forward(upTo: 2)
            return shuttle.rate
        }
        #expect(rates == [1, 2, 2, 2, 2])
        shuttle.forward()
        #expect(shuttle.rate == 4)
    }

    @Test func fractionalNonDropCountsEveryNominalFrameLabel() {
        let rate = FrameRate("30000/1001")!
        #expect(MediaFormatting.timecode(frame: 1798, rate: rate) == "00:00:59:28")
        #expect(MediaFormatting.timecode(frame: 1799, rate: rate) == "00:00:59:29")
        #expect(MediaFormatting.timecode(frame: 1800, rate: rate) == "00:01:00:00")
    }

    @Test func shuttleDoublesUpToTheLimitAndReversesAtOneX() {
        var shuttle = Shuttle()
        shuttle.forward()
        #expect(shuttle.rate == 1)
        for _ in 0..<5 { shuttle.forward() }
        #expect(shuttle.rate == 8)
        shuttle.reverse()
        #expect(shuttle.rate == -1)
        shuttle.reverse()
        #expect(shuttle.rate == -2)
        shuttle.stop()
        #expect(shuttle.rate == 0)
        shuttle.toggle()
        #expect(shuttle.rate == 1)
        shuttle.forward()
        shuttle.toggle()
        #expect(shuttle.rate == 0)
    }

    @Test func formatsTimecodes() throws {
        let rate24 = try #require(FrameRate("24/1"))
        #expect(MediaFormatting.timecode(frame: 0, rate: rate24) == "00:00:00:00")
        #expect(MediaFormatting.timecode(frame: 47, rate: rate24) == "00:00:01:23")
        #expect(MediaFormatting.timecode(frame: 24 * 3661 + 5, rate: rate24) == "01:01:01:05")
        let ntsc = try #require(FrameRate("30000/1001"))
        #expect(MediaFormatting.timecode(frame: 29, rate: ntsc) == "00:00:00:29")
        #expect(MediaFormatting.timecode(frame: 30, rate: ntsc) == "00:00:01:00")
        #expect(MediaFormatting.rulerLabel(seconds: 65, showsFraction: false) == "1:05")
        #expect(MediaFormatting.rulerLabel(seconds: 3725.5, showsFraction: true) == "1:02:05.50")
    }

    @Test func filmstripUsesAPowerOfTwoFrameGrid() throws {
        let rate = try #require(FrameRate("24/1"))
        #expect(Filmstrip.frameStep(tileSeconds: 0.01, rate: rate) == 1)
        #expect(Filmstrip.frameStep(tileSeconds: 1, rate: rate) == 16)
        #expect(Filmstrip.frameStep(tileSeconds: 10, rate: rate) == 128)
        #expect(Filmstrip.frame(forTileAt: 1.5, step: 16, rate: rate, lastFrame: 1000) == 32)
        #expect(Filmstrip.frame(forTileAt: 100, step: 16, rate: rate, lastFrame: 47) == 47)
        #expect(Filmstrip.frame(forTileAt: -1, step: 4, rate: rate, lastFrame: 47) == 0)
    }
}
