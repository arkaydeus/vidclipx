import Foundation
import Testing
@testable import VidClipXCore

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

/// A probed source: 1920×1080 H.264 at 24 fps (stream 0) with stereo AAC (stream 1), unless changed.
func exportInfo(
    codec: String = "h264", width: Int? = 1920, height: Int? = 1080, rate: String? = "24/1",
    pixelFormat: String? = "yuv420p", video: Bool = true, audio: Bool = true, rawDepth: String? = nil
) -> MediaInfo {
    var streams: [MediaProbe.Stream] = []
    if video {
        var stream = MediaProbe.Stream(
            index: 0, codecType: "video", codecName: codec, width: width, height: height,
            rFrameRate: rate, avgFrameRate: rate, timeBase: "1/12288"
        )
        stream.pixelFormat = pixelFormat
        stream.bitsPerRawSample = rawDepth
        streams.append(stream)
    }
    if audio {
        streams.append(MediaProbe.Stream(
            index: video ? 1 : 0, codecType: "audio", codecName: "aac", sampleRate: "48000", channels: 2
        ))
    }
    return MediaInfo(probe: MediaProbe(streams: streams, format: .init(formatName: "mov,mp4,m4a,3gp,3g2,mj2", duration: "10.000000")))
}

@Suite struct ExportPlannerTests {
    let source = URL(filePath: "/Videos/Original Clip.webm")
    let output = URL(filePath: "/Exports/.clip.partial")

    /// Two ranges (frames 24–47 and 96–143 at 24 fps), −6 dB on the second, +3 dB master.
    func twoRangeEdit() -> EditModel {
        var edit = EditModel(
            ranges: [
                KeepRange(start: t(1, 1), end: t(2, 1)),
                KeepRange(start: t(4, 1), end: t(6, 1), gain: Decibels(-6), fadeIn: t(1, 10), fadeOut: .zero),
            ],
            masterGain: Decibels(3)
        )
        edit.setDefaultFade(t(1, 50))
        return edit
    }

    func plan(
        _ options: ExportOptions = ExportOptions(mode: .h264), info: MediaInfo = exportInfo(), edit: EditModel? = nil,
        offset: RationalTime = .zero
    ) throws -> ExportPlan {
        try ExportPlanner.plan(
            source: ExportSource(url: source, info: info, timelineOffset: offset),
            edit: edit ?? twoRangeEdit(), options: options, output: output
        )
    }

    func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }

    func filterGraph(_ plan: ExportPlan) -> String { value(after: "-filter_complex", in: plan.arguments) ?? "" }

    // MARK: Ranges, gains and fades

    @Test func eachRangeIsAnInputOfTheOriginalSeekedBeforeIt() throws {
        let plan = try plan()
        let arguments = plan.arguments
        let inputs = arguments.indices.filter { arguments[$0] == "-i" }.map { arguments[$0 + 1] }
        #expect(inputs == [source.path, source.path])
        // The first range starts at 1 s, so its input needs no seek; the second seeks to 3 s.
        let firstInput = arguments.firstIndex(of: "-i")!
        #expect(!arguments[..<firstInput].contains("-ss"))
        #expect(arguments.contains(["-ss", "3", "-t", "3.5"]))
        #expect(arguments.contains(["-t", "2.5"]))
        #expect(plan.duration == t(3, 1))
        #expect(plan.output == output)
        #expect(arguments.last == output.path)
        // Only local files and media demuxers are read.
        #expect(arguments.filter { $0 == "-protocol_whitelist" }.count == 2)
    }

    @Test func filterGraphTrimsGainsFadesAndConcatenatesInOrder() throws {
        let graph = filterGraph(try plan()).split(separator: ";").map(String.init)
        #expect(graph[0] == "[0:0]settb=1/12288,trim=start_pts=12288:end_pts=24576,settb=AVTB,setpts=PTS-STARTPTS+0/TB[v0]")
        #expect(graph[1].hasPrefix("[0:1]atrim=start=1:end=2,asetpts=PTS-(1)/TB,aresample=async=1:first_pts=0,apad=whole_dur=1,atrim=duration=1,"))
        #expect(graph[1].hasSuffix("afade=t=in:st=0:d=0.02,afade=t=out:st=0.98:d=0.02[a0]"))
        #expect(graph[2] == "[1:0]settb=1/12288,trim=start_pts=49152:end_pts=73728,settb=AVTB,setpts=PTS-STARTPTS+1/TB[v1]")
        #expect(graph[3].hasPrefix("[1:1]atrim=start=4:end=6,asetpts=PTS-(4)/TB,"))
        // −6 dB, a 100 ms fade-in override, and no fade-out (override of zero).
        #expect(graph[3].hasSuffix("volume=0.501187,afade=t=in:st=0:d=0.1[a1]"))
        #expect(Array(graph.dropFirst(4)) == [
            "[v0][v1]interleave=n=2[vc]", "[a0][a1]concat=n=2:v=0:a=1[ac]",
            "[vc]format=yuv420p[vout]", "[ac]volume=1.412538[aout]",
        ])
    }

    @Test func fadesAreLimitedToHalfTheRangeAndSilenceMutes() throws {
        var edit = EditModel(ranges: [KeepRange(start: .zero, end: t(1, 10), gain: .silence, fadeIn: t(1, 1), fadeOut: t(1, 1))])
        edit.setMasterGain(.unity)
        let graph = filterGraph(try plan(edit: edit))
        #expect(graph.contains("atrim=duration=0.1,volume=0.000000,afade=t=in:st=0:d=0.05,afade=t=out:st=0.05:d=0.05[a0]"))
        #expect(graph.contains("trim=start_pts=0:end_pts=1229,"))
        #expect(graph.hasSuffix("[ac]anull[aout]"))
    }

    @Test func timelineOffsetMapsPreviewTimesToTheOriginal() throws {
        let edit = EditModel(ranges: [KeepRange(start: t(3, 1), end: t(4, 1))], defaultFade: .zero)
        let plan = try plan(edit: edit, offset: t(-1, 12))
        // The seek leaves a preroll; the filter uses absolute source timestamps.
        #expect(plan.arguments.contains(["-ss", "1.916666"]))
        #expect(filterGraph(plan).contains("atrim=start=2.916667:end=3.916667"))
    }

    @Test func emptyEditsAndPassthroughAreRejected() throws {
        #expect(throws: ExportError.nothingToExport) { try plan(edit: EditModel()) }
        // Passthrough is planned by SmartRenderPlanner, not as one ffmpeg run.
        #expect(throws: ExportError.self) { try plan(ExportOptions(mode: .passthrough)) }
    }

    @Test func audioOnlyAndVideoOnlySourcesMapOnlyTheirStreams() throws {
        let audioOnly = try plan(info: exportInfo(video: false))
        #expect(!audioOnly.arguments.contains("-c:v"))
        #expect(filterGraph(audioOnly).contains("concat=n=2:v=0:a=1[ac]"))
        #expect(filterGraph(audioOnly).contains("[0:0]atrim"))

        let videoOnly = try plan(info: exportInfo(audio: false))
        #expect(!videoOnly.arguments.contains("-c:a"))
        #expect(filterGraph(videoOnly).contains("[v0][v1]interleave=n=2[vc];"))
        #expect(!filterGraph(videoOnly).contains("atrim"))
    }

    // MARK: Codecs and options

    @Test func defaultPresetIsPassthroughAndTheH264FallbackIsConstantQualityAtSourceSizeInAFaststartMP4() throws {
        #expect(ExportOptions.default == ExportOptions(
            mode: .passthrough, resolution: .source, quality: .constantQuality(65), frameRate: .source, container: .mp4
        ))
        #expect(ExportOptions.default.adjusted(for: exportInfo(codec: "h264")).mode == .passthrough)
        #expect(ExportOptions.default.adjusted(for: exportInfo(codec: "hevc")).mode == .passthrough)
        #expect(ExportOptions.default.adjusted(for: exportInfo(codec: "vp9")) == ExportOptions(mode: .h264))
        let arguments = try plan().arguments
        #expect(value(after: "-c:v", in: arguments) == "h264_videotoolbox")
        #expect(value(after: "-q:v", in: arguments) == "65")
        #expect(!arguments.contains("-b:v"))
        #expect(value(after: "-profile:v", in: arguments) == "high")
        #expect(value(after: "-g", in: arguments) == "48")
        #expect(value(after: "-c:a", in: arguments) == "aac_at")
        #expect(value(after: "-b:a", in: arguments) == "192k")
        #expect(value(after: "-movflags", in: arguments) == "+faststart")
        #expect(value(after: "-f", in: arguments) == "mp4")
        #expect(value(after: "-progress", in: arguments) == "pipe:1")
        #expect(value(after: "-map_chapters", in: arguments) == "-1")
        #expect(!arguments.contains("-tag:v"))
        #expect(!filterGraph(try plan()).contains("scale="))
        #expect(!filterGraph(try plan()).contains("fps="))
    }

    @Test func hevcIsTaggedHvc1AndKeepsTenBitSources() throws {
        let arguments = try plan(ExportOptions(mode: .hevc)).arguments
        #expect(value(after: "-c:v", in: arguments) == "hevc_videotoolbox")
        #expect(value(after: "-tag:v", in: arguments) == "hvc1")
        #expect(value(after: "-profile:v", in: arguments) == "main")

        let tenBit = try plan(ExportOptions(mode: .hevc), info: exportInfo(codec: "vp9", pixelFormat: "yuv420p10le"))
        #expect(value(after: "-profile:v", in: tenBit.arguments) == "main10")
        #expect(filterGraph(tenBit).contains("format=p010le[vout]"))
        // H.264 always encodes 8-bit 4:2:0.
        let h264 = try plan(info: exportInfo(codec: "vp9", pixelFormat: "yuv420p10le"))
        #expect(filterGraph(h264).contains("format=yuv420p[vout]"))
    }

    @Test(arguments: ["nv12", "nv16", "yuv410p", "yuyv422"])
    func eightBitLayoutsUseTheMainProfile(pixelFormat: String) throws {
        let plan = try plan(ExportOptions(mode: .hevc), info: exportInfo(pixelFormat: pixelFormat))
        #expect(value(after: "-profile:v", in: plan.arguments) == "main")
        #expect(filterGraph(plan).contains("format=yuv420p"))
    }

    @Test(arguments: ["yuv420p10le", "p010le", "p012le", "yuv422p12be", "yuv444p16le", "rgb48le"])
    func highBitDepthLayoutsUseTheMain10Profile(pixelFormat: String) throws {
        let plan = try plan(ExportOptions(mode: .hevc), info: exportInfo(pixelFormat: pixelFormat))
        #expect(value(after: "-profile:v", in: plan.arguments) == "main10")
        #expect(filterGraph(plan).contains("format=p010le"))
    }

    @Test func reportedComponentDepthTakesPrecedenceOverTheFormatName() throws {
        let options = ExportOptions(mode: .hevc)
        let highDepth = try plan(options, info: exportInfo(pixelFormat: "unknown-format", rawDepth: "12"))
        #expect(value(after: "-profile:v", in: highDepth.arguments) == "main10")
        let eightBit = try plan(options, info: exportInfo(pixelFormat: "yuv420p10le", rawDepth: "8"))
        #expect(value(after: "-profile:v", in: eightBit.arguments) == "main")
    }

    @Test(arguments: [("24", "24000/1001"), ("30", "30000/1001"), ("60", "60000/1001")])
    func fractionalRateBelowTheSourceGetsAFilter(source: String, selected: String) throws {
        let rate = try #require(FrameRate(selected))
        let options = ExportOptions(mode: .h264, frameRate: .fixed(rate))
        #expect(filterGraph(try plan(options, info: exportInfo(rate: source))).contains("fps=\(rate)"))
        #expect(!ExportFrameRate.fixed(FrameRate(source)!).isAvailable(sourceRate: rate))
    }

    @Test func bitrateQualityUsesATargetBitrate() throws {
        let arguments = try plan(ExportOptions(mode: .h264, quality: .bitrate(kilobits: 12_000))).arguments
        #expect(value(after: "-b:v", in: arguments) == "12000k")
        #expect(!arguments.contains("-q:v"))
        #expect(value(after: "-q:v", in: try plan(ExportOptions(mode: .h264, quality: .constantQuality(250))).arguments) == "100")
        #expect(ExportQuality.suggestedBitrate(shortSide: 1080) == 8000)
        #expect(ExportQuality.suggestedBitrate(shortSide: 2160) == 40_000)
    }

    @Test func resolutionScalesDownByTheShortSideAndNeverUpscales() throws {
        let p720 = filterGraph(try plan(ExportOptions(mode: .h264, resolution: .p720)))
        #expect(p720.contains("[vc]scale=w='if(gte(iw,ih),-2,min(iw,720))':h='if(gte(iw,ih),min(ih,720),-2)',format=yuv420p[vout]"))
        // Portrait 1080×1920 to 720p is 720 wide.
        let portrait = filterGraph(try plan(ExportOptions(mode: .h264, resolution: .p720), info: exportInfo(width: 1080, height: 1920)))
        #expect(portrait.contains("min(iw,720)"))

        // 2160p and 1080p from a 1080p source keep the source size: no scale at all.
        #expect(!filterGraph(try plan(ExportOptions(mode: .h264, resolution: .p2160))).contains("scale="))
        #expect(!filterGraph(try plan(ExportOptions(mode: .h264, resolution: .p1080))).contains("scale="))
        #expect(!ExportResolution.p1440.isAvailable(sourceShortSide: 1080))
        #expect(ExportResolution.p1080.isAvailable(sourceShortSide: 1080))
        #expect(ExportResolution.p2160.isAvailable(sourceShortSide: nil))
        #expect(ExportResolution.source.isAvailable(sourceShortSide: 360))

        // Odd source sizes are cropped to even ones for 4:2:0.
        let odd = filterGraph(try plan(info: exportInfo(width: 641, height: 361)))
        #expect(odd.contains("[vc]scale=w='trunc(iw/2)*2':h='trunc(ih/2)*2',format=yuv420p[vout]"))
    }

    @Test func frameRateIsLoweredButNeverRaised() throws {
        let rate = FrameRate(numerator: 24000, denominator: 1001)!
        let lowered = try plan(ExportOptions(mode: .h264, frameRate: .fixed(rate)), info: exportInfo(rate: "60/1"))
        #expect(filterGraph(lowered).contains("fps=24000/1001,format=yuv420p[vout]"))
        #expect(value(after: "-g", in: lowered.arguments) == "48")

        let raised = try plan(ExportOptions(mode: .h264, frameRate: .fixed(FrameRate(numerator: 60, denominator: 1)!)))
        #expect(!filterGraph(raised).contains("fps="))
        let same = try plan(ExportOptions(mode: .h264, frameRate: .fixed(FrameRate(numerator: 24, denominator: 1)!)))
        #expect(!filterGraph(same).contains("fps="))

        let source = FrameRate(numerator: 30, denominator: 1)!
        #expect(ExportFrameRate.fixed(FrameRate(numerator: 30000, denominator: 1001)!).isAvailable(sourceRate: source))
        #expect(ExportFrameRate.fixed(FrameRate(numerator: 30, denominator: 1)!).isAvailable(sourceRate: source))
        #expect(!ExportFrameRate.fixed(FrameRate(numerator: 50, denominator: 1)!).isAvailable(sourceRate: source))
    }

    @Test func movOutputsUseTheQuickTimeMuxerWithoutFaststart() throws {
        let arguments = try plan(ExportOptions(mode: .h264, container: .mov)).arguments
        #expect(value(after: "-f", in: arguments) == "mov")
        #expect(!arguments.contains("-movflags"))
    }

    @Test func optionsAboveTheSourceFallBackToTheDefaults() {
        let info = exportInfo(codec: "vp9", width: 1280, height: 720, rate: "25/1")
        let adjusted = ExportOptions(
            mode: .passthrough, resolution: .p1080, quality: .bitrate(kilobits: 5000),
            frameRate: .fixed(FrameRate(numerator: 30, denominator: 1)!), container: .mov
        ).adjusted(for: info)
        #expect(adjusted == ExportOptions(mode: .h264, resolution: .source, quality: .bitrate(kilobits: 5000), frameRate: .source, container: .mov))
    }

    // MARK: Passthrough and naming

    @Test func passthroughIsOfferedOnlyForH264AndHEVCVideo() {
        #expect(ExportMode.passthrough.availability(for: exportInfo(codec: "h264")).isAvailable)
        #expect(ExportMode.passthrough.availability(for: exportInfo(codec: "hevc")).isAvailable)
        for codec in ["vp9", "av1", "mpeg4"] {
            let availability = ExportMode.passthrough.availability(for: exportInfo(codec: codec))
            #expect(!availability.isAvailable)
            #expect(availability.reason?.contains("needs H.264 or HEVC") == true)
        }
        #expect(ExportMode.passthrough.availability(for: exportInfo(codec: "vp9")).reason?.contains("VP9") == true)
        #expect(ExportMode.passthrough.availability(for: exportInfo(video: false)).reason == "Passthrough needs a video source.")
        #expect(ExportMode.h264.availability(for: exportInfo(codec: "av1")).isAvailable)
        #expect(ExportMode.hevc.availability(for: exportInfo(codec: "vp9")).isAvailable)
    }

    @Test func suggestedNamesAndFolder() {
        #expect(ExportNaming.suggestedFileName(title: "My Video", container: .mp4) == "My Video (clip).mp4")
        #expect(ExportNaming.suggestedFileName(title: "AC/DC: Live", container: .mov) == "AC-DC- Live (clip).mov")
        #expect(ExportNaming.suggestedFileName(title: " ..hidden ", container: .mp4) == "hidden (clip).mp4")
        #expect(ExportNaming.suggestedFileName(title: "", container: .mp4) == "Untitled (clip).mp4")
        let long = ExportNaming.suggestedFileName(title: String(repeating: "é", count: 300), container: .mp4)
        #expect(long.utf8.count <= 200 + " (clip).mp4".utf8.count)
        #expect(ExportNaming.exportsFolder(in: URL(filePath: "/Movies/VidClipX")).path == "/Movies/VidClipX/Exports")
    }

    @Test func secondsAreFormattedToTheMicrosecond() {
        #expect(ExportPlanner.seconds(t(31, 24)) == "1.291667")
        #expect(ExportPlanner.seconds(t(1, 2)) == "0.5")
        #expect(ExportPlanner.seconds(t(2, 1)) == "2")
        #expect(ExportPlanner.seconds(.zero) == "0")
        #expect(ExportPlanner.seconds(t(-1, 4)) == "-0.25")
        #expect(ExportPlanner.seekPoint(before: t(1, 2)) == .zero)
        #expect(ExportPlanner.seekPoint(before: t(31, 12)) == t(1_583_333, 1_000_000))
    }

    @Test func progressReadsSpeed() {
        var progress = FFmpegProgress()
        let parsed = progress.feed("speed=2.5x")
        #expect(parsed)
        #expect(progress.speed == 2.5)
        let unknown = progress.feed("speed=N/A")
        #expect(!unknown)
        #expect(progress.speed == 2.5)
    }
}
