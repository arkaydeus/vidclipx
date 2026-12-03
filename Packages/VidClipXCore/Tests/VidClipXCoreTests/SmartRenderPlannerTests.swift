import Foundation
import Testing
@testable import VidClipXCore

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

/// Smart render planning (spec §6), with a 24 fps source in a 1/12288 timebase: frame N is
/// presented at 512·N, and keyframes come every `gop` frames.
@Suite struct SmartRenderPlannerTests {
    typealias Piece = SmartRenderPlanner.Piece
    let url = URL(filePath: "/Videos/Source.mp4")
    static let tick: Int64 = 512

    func source(
        frames: Int = 96, gop: Int = 12, codec: String = "h264", profile: String? = "High", level: Int? = 40,
        pixelFormat: String = "yuv420p", keyframes: [Int]? = nil
    ) -> ExportSource {
        var info = exportInfo(codec: codec, width: 320, height: 240, pixelFormat: pixelFormat)
        info.video?.profile = profile
        info.probe.streams[0].level = level
        info.probe.streams[0].colorPrimaries = "bt709"
        info.probe.streams[0].colorTransfer = "unknown"
        let keyframeFrames = keyframes ?? Array(stride(from: 0, to: frames, by: gop))
        return ExportSource(
            url: url, info: info, keyframePTS: keyframeFrames.map { Int64($0) * Self.tick },
            framePTS: (0..<frames).map { Int64($0) * Self.tick }, videoEnd: t(Int64(frames), 24)
        )
    }

    func range(_ first: Int64, through last: Int64) -> KeepRange {
        KeepRange(start: t(first, 24), end: t(last + 1, 24))
    }

    func pieces(_ first: Int64, _ limit: Int64, keyframes: [Int64] = [0, 12, 24, 36, 48], end: Int64? = 60) -> [Piece] {
        SmartRenderPlanner.pieces(first: first, limit: limit, keyframes: keyframes, endOfStream: end)
    }

    // MARK: Segment planning

    @Test func cutsOffKeyframesGetAHeadACopiedMiddleAndATail() {
        #expect(pieces(5, 31) == [Piece(kind: .encode, first: 5, limit: 12), Piece(kind: .copy, first: 12, limit: 24), Piece(kind: .encode, first: 24, limit: 31)])
        #expect(pieces(5, 40) == [Piece(kind: .encode, first: 5, limit: 12), Piece(kind: .copy, first: 12, limit: 36), Piece(kind: .encode, first: 36, limit: 40)])
    }

    @Test func aRangeStartingOnAKeyframeHasNoHead() {
        #expect(pieces(12, 31) == [Piece(kind: .copy, first: 12, limit: 24), Piece(kind: .encode, first: 24, limit: 31)])
    }

    @Test func aRangeEndingOnAKeyframeOrTheEndOfTheStreamHasNoTail() {
        #expect(pieces(5, 24) == [Piece(kind: .encode, first: 5, limit: 12), Piece(kind: .copy, first: 12, limit: 24)])
        #expect(pieces(12, 36) == [Piece(kind: .copy, first: 12, limit: 36)])
        #expect(pieces(50, 60) == [Piece(kind: .encode, first: 50, limit: 60)])
        #expect(pieces(40, 60) == [Piece(kind: .encode, first: 40, limit: 48), Piece(kind: .copy, first: 48, limit: 60)])
        // Unknown end of stream: no copy boundary at the end, so head and tail meet.
        #expect(pieces(40, 60, end: nil) == [Piece(kind: .encode, first: 40, limit: 60)])
    }

    @Test func aRangeWithoutAKeyframeIsReencodedWhole() {
        #expect(pieces(13, 23) == [Piece(kind: .encode, first: 13, limit: 23)])
        #expect(pieces(5, 12) == [Piece(kind: .encode, first: 5, limit: 12)])
        #expect(pieces(5, 31, keyframes: []) == [Piece(kind: .encode, first: 5, limit: 31)])
    }

    @Test func aRangeWithOneKeyframeAndNoLaterBoundaryIsOneReencodedPiece() {
        #expect(pieces(5, 20) == [Piece(kind: .encode, first: 5, limit: 20)])
        #expect(pieces(12, 20) == [Piece(kind: .encode, first: 12, limit: 20)])
    }

    @Test func singleFrameRanges() {
        #expect(pieces(12, 13) == [Piece(kind: .encode, first: 12, limit: 13)])
        #expect(pieces(13, 14) == [Piece(kind: .encode, first: 13, limit: 14)])
        #expect(pieces(59, 60) == [Piece(kind: .encode, first: 59, limit: 60)])
        // A one-frame GOP before the next keyframe is copied.
        #expect(pieces(12, 13, keyframes: [0, 12, 13]) == [Piece(kind: .copy, first: 12, limit: 13)])
        #expect(pieces(7, 7).isEmpty)
    }

    @Test func rangesAtTheStartOfTheFile() {
        #expect(pieces(0, 30) == [Piece(kind: .copy, first: 0, limit: 24), Piece(kind: .encode, first: 24, limit: 30)])
        #expect(pieces(0, 60) == [Piece(kind: .copy, first: 0, limit: 60)])
    }

    @Test func multipleRangesBecomeSegmentsWithFrameCountsAndExactDurations() throws {
        let source = source()
        let edit = EditModel(ranges: [range(5, through: 31), range(38, through: 40), range(48, through: 62), range(81, through: 95)])
        let segments = try SmartRenderPlanner.segments(source: source, edit: edit)
        #expect(segments.map(\.kind) == [.encode, .copy, .encode, .encode, .copy, .encode, .encode, .copy])
        #expect(segments.map(\.range) == [0, 0, 0, 1, 2, 2, 3, 3])
        #expect(segments.map(\.frameCount) == [7, 12, 8, 3, 12, 3, 3, 12])
        #expect(segments.map(\.firstPTS) == [5, 12, 24, 38, 48, 60, 81, 84].map { $0 * Self.tick })
        #expect(segments.last?.limitPTS == 96 * Self.tick)
        #expect(segments.map(\.duration) == [7, 12, 8, 3, 12, 3, 3, 12].map { t($0, 24) })
        #expect(segments.reduce(RationalTime.zero) { $0 + $1.duration } == edit.duration)
    }

    @Test func segmentsWithoutAFrameIndexHaveNoFrameCounts() throws {
        var source = source()
        source.framePTS = nil
        let segments = try SmartRenderPlanner.segments(source: source, edit: EditModel(ranges: [range(5, through: 30)]))
        #expect(segments.map(\.kind) == [.encode, .copy, .encode])
        #expect(segments.allSatisfy { $0.frameCount == nil })
        #expect(throws: ExportError.self) {
            try SmartRenderPlanner.segments(source: ExportSource(url: url, info: exportInfo(video: false)), edit: EditModel())
        }
    }

    // MARK: Blockers and encoder matching

    @Test func hevcThatMixesCopiedAndReencodedVideoNeedsAFallback() throws {
        let hevc = source(codec: "hevc", profile: "Main")
        let mixed = try SmartRenderPlanner.segments(source: hevc, edit: EditModel(ranges: [range(5, through: 30)]))
        let blocker = try #require(SmartRenderPlanner.blocker(for: mixed, info: hevc.info))
        #expect(blocker.kind == .hevcCutsOffKeyframes)
        #expect(blocker.message.hasPrefix("HEVC cuts must be on keyframes to export without re-encoding"))
        let copied = try SmartRenderPlanner.segments(source: hevc, edit: EditModel(ranges: [range(12, through: 35)]))
        #expect(SmartRenderPlanner.blocker(for: copied, info: hevc.info) == nil)
        let h264 = source()
        #expect(SmartRenderPlanner.blocker(for: try SmartRenderPlanner.segments(source: h264, edit: EditModel(ranges: [range(5, through: 30)])), info: h264.info) == nil)
    }

    @Test func profilesVideoToolboxCantEncodeNeedAFallbackOnlyWhenCutsAreReencoded() throws {
        let high10 = source(profile: "High 10", pixelFormat: "yuv420p10le")
        let reencoded = try SmartRenderPlanner.segments(source: high10, edit: EditModel(ranges: [range(5, through: 30)]))
        #expect(SmartRenderPlanner.blocker(for: reencoded, info: high10.info)?.message.contains("High 10") == true)
        #expect(SmartRenderPlanner.blocker(for: reencoded, info: high10.info)?.kind == .unsupportedEncoder)
        let copied = try SmartRenderPlanner.segments(source: high10, edit: EditModel(ranges: [range(12, through: 23)]))
        #expect(SmartRenderPlanner.blocker(for: copied, info: high10.info) == nil)
        let yuv422 = source(profile: "High", pixelFormat: "yuv422p")
        #expect(SmartRenderPlanner.blocker(for: reencoded, info: yuv422.info)?.message.contains("yuv422p") == true)
        for profile in ["High 4:2:2", "High 4:4:4 Predictive"] {
            let unsupported = source(profile: profile)
            #expect(SmartRenderPlanner.blocker(for: reencoded, info: unsupported.info)?.message.contains(profile) == true)
        }
    }

    @Test func thePlanCarriesTheSameBlockerAsTheSegments() throws {
        let hevc = source(codec: "hevc", profile: "Main")
        let edit = EditModel(ranges: [range(5, through: 30)])
        let plan = try SmartRenderPlanner.plan(source: hevc, edit: edit)
        #expect(plan.segments == (try SmartRenderPlanner.segments(source: hevc, edit: edit)))
        #expect(plan.blocker == SmartRenderPlanner.blocker(for: plan.segments, info: hevc.info))
        #expect(try SmartRenderPlanner.plan(source: source(), edit: edit).blocker == nil)
    }

    // MARK: Export sheet check

    @Test func theSheetCheckOffersSnappingAndSaysHowFarCutsMove() throws {
        let hevc = source(codec: "hevc", profile: "Main")
        // Frames 5…30: the start snaps back 5 frames to 0, the end forward 5 frames to 36.
        let edit = EditModel(ranges: [range(5, through: 30), range(50, through: 59)])
        let check = try #require(SmartRenderPlanner.check(source: hevc, edit: edit))
        #expect(check.blocker?.kind == .hevcCutsOffKeyframes)
        #expect(check.snappedEdit == SmartRenderPlanner.snappedToKeyframes(edit, source: hevc))
        // 50 → 48 and 60 stays: at most 5 frames.
        #expect(check.largestSnapShift == t(5, 24))
        #expect(SmartRenderPlanner.largestSnapShift(edit, source: hevc) == t(5, 24))
        let snapped = try #require(check.snappedEdit)
        #expect(try SmartRenderPlanner.plan(source: hevc, edit: snapped).blocker == nil)
    }

    @Test func aSingleHEVCGOPStillRequiresTheExportChoice() throws {
        let hevc = source(codec: "hevc", profile: "Main")
        let edit = EditModel(ranges: [range(13, through: 22)])
        let original = try SmartRenderPlanner.plan(source: hevc, edit: edit)
        #expect(original.segments.map(\.kind) == [.encode])
        #expect(original.blocker?.kind == .hevcCutsOffKeyframes)

        let check = try #require(SmartRenderPlanner.check(source: hevc, edit: edit))
        #expect(check.blocker == original.blocker)
        let snapped = try #require(check.snappedEdit)
        let plan = try SmartRenderPlanner.plan(source: hevc, edit: snapped)
        #expect(plan.blocker == nil)
        #expect(plan.segments.map(\.kind) == [.copy])
        #expect(plan.segments.first?.firstPTS == 12 * Self.tick)
        #expect(plan.segments.first?.limitPTS == 24 * Self.tick)
        #expect(plan.segments.first?.frameCount == 12)
    }

    @Test(arguments: [Int64(10), 16])
    func snappingCannotDropAllOrPartOfARangeBeforeTheFirstKeyframe(leadingLastFrame: Int64) throws {
        let high10 = source(profile: "High 10", pixelFormat: "yuv420p10le", keyframes: [12, 24, 36, 48])
        let edit = EditModel(ranges: [range(5, through: leadingLastFrame), range(24, through: 35)])
        let check = try #require(SmartRenderPlanner.check(source: high10, edit: edit))
        #expect(check.blocker?.kind == .unsupportedEncoder)
        #expect(check.snappedEdit == nil)
        #expect(check.largestSnapShift == .zero)
        #expect(SmartRenderPlanner.snappedToKeyframes(edit, source: high10) == edit)
    }

    @Test func theSheetCheckIsClearWhenNothingBlocks() throws {
        let h264 = source()
        let check = try #require(SmartRenderPlanner.check(source: h264, edit: EditModel(ranges: [range(5, through: 30)])))
        #expect(check.blocker == nil)
        #expect(check.snappedEdit == nil)
        let hevc = source(codec: "hevc", profile: "Main")
        let aligned = EditModel(ranges: [range(12, through: 35)])
        #expect(SmartRenderPlanner.check(source: hevc, edit: aligned)?.blocker == nil)
        #expect(SmartRenderPlanner.largestSnapShift(aligned, source: hevc) == .zero)
        #expect(SmartRenderPlanner.check(source: ExportSource(url: url, info: exportInfo(video: false)), edit: aligned) == nil)
    }

    @Test func theSheetCheckOffersOnlyAFullReencodeWhenSnappingCantHelp() throws {
        // No frame index: a range ending at the end of the video keeps a re-encoded tail even
        // though both cuts are on boundaries, and snapping leaves it unchanged.
        var hevc = source(codec: "hevc", profile: "Main")
        hevc.framePTS = nil
        let edit = EditModel(ranges: [KeepRange(start: t(48, 24), end: t(96, 24))])
        #expect(SmartRenderPlanner.snappedToKeyframes(edit, source: hevc) == edit)
        let check = try #require(SmartRenderPlanner.check(source: hevc, edit: edit))
        #expect(check.blocker != nil)
        #expect(check.snappedEdit == nil)
        #expect(check.largestSnapShift == .zero)

        // A profile VideoToolbox can't encode, with cuts off keyframes: snapping copies everything.
        let high10 = source(profile: "High 10", pixelFormat: "yuv420p10le")
        let profileCheck = try #require(SmartRenderPlanner.check(source: high10, edit: EditModel(ranges: [range(5, through: 30)])))
        #expect(profileCheck.blocker?.kind == .unsupportedEncoder)
        #expect(profileCheck.snappedEdit != nil)
    }

    @Test func movingCutsWithoutAFrameIndexCanStillLeaveAnEncodedTail() throws {
        var hevc = source(codec: "hevc", profile: "Main")
        hevc.framePTS = nil
        let edit = EditModel(ranges: [range(49, through: 90)])
        let candidate = SmartRenderPlanner.snappedToKeyframes(edit, source: hevc)
        #expect(candidate.ranges.first?.start == t(48, 24))
        #expect(candidate.ranges.first?.end == t(96, 24))
        #expect(try SmartRenderPlanner.plan(source: hevc, edit: candidate).segments.map(\.kind) == [.copy, .encode])

        let check = try #require(SmartRenderPlanner.check(source: hevc, edit: edit))
        #expect(check.blocker?.kind == .hevcCutsOffKeyframes)
        #expect(check.snappedEdit == nil)
        #expect(check.largestSnapShift == .zero)
    }

    @Test func theEncoderMatchesProfileLevelPixelFormatAndColour() throws {
        let high = try SmartRenderEncoder.matching(source(profile: "High", level: 13).info).get()
        #expect(high.codec == .h264)
        #expect(high.profile == "high")
        // Level 1.3 is Baseline-only in VideoToolbox; High gets the next level up.
        #expect(high.level == "3.0")
        #expect(high.pixelFormat == "yuv420p")
        #expect(high.colorFilter == "setparams=color_primaries=bt709")
        let baseline = try SmartRenderEncoder.matching(source(profile: "Constrained Baseline", level: 13).info).get()
        #expect(baseline.profile == "constrained_baseline")
        #expect(baseline.level == "1.3")
        #expect(try SmartRenderEncoder.matching(source(profile: "Main", level: 41).info).get().level == "4.1")
        #expect(try SmartRenderEncoder.matching(source(profile: "Main", level: 62).info).get().level == nil)
        #expect(try SmartRenderEncoder.matching(source(profile: "Main", level: nil).info).get().level == nil)
        let full = try SmartRenderEncoder.matching(source(pixelFormat: "yuvj420p").info).get()
        #expect(full.colorFilter == "setparams=range=pc:color_primaries=bt709")

        let main10 = try SmartRenderEncoder.matching(source(codec: "hevc", profile: "Main 10", pixelFormat: "yuv420p10le").info).get()
        #expect(main10.codec == .hevc)
        #expect(main10.profile == "main10")
        #expect(main10.pixelFormat == "p010le")
        #expect(main10.level == nil)
        #expect(try SmartRenderEncoder.matching(source(codec: "hevc", profile: "Main").info).get().profile == "main")
        #expect(throws: SmartRenderEncoder.Unsupported.self) {
            try SmartRenderEncoder.matching(source(codec: "hevc", profile: "Rext", pixelFormat: "yuv444p").info).get()
        }
    }

    // MARK: Audio

    @Test func audioIsCopiedOnlyWithoutAdjustmentsAndForAppleCodecs() {
        let info = exportInfo()
        var plain = EditModel(ranges: [range(0, through: 23)], defaultFade: .zero)
        #expect(!SmartRenderPlanner.hasAudioAdjustments(plain))
        #expect(SmartRenderPlanner.canCopyAudio(info, edit: plain))
        plain.setMasterGain(Decibels(-3))
        #expect(SmartRenderPlanner.hasAudioAdjustments(plain))
        #expect(!SmartRenderPlanner.canCopyAudio(info, edit: plain))
        #expect(SmartRenderPlanner.hasAudioAdjustments(EditModel(ranges: [range(0, through: 23)])))
        #expect(SmartRenderPlanner.hasAudioAdjustments(EditModel(ranges: [KeepRange(start: .zero, end: t(1, 1), gain: Decibels(2))], defaultFade: .zero)))
        #expect(SmartRenderPlanner.hasAudioAdjustments(EditModel(ranges: [KeepRange(start: .zero, end: t(1, 1), fadeOut: t(1, 10))], defaultFade: .zero)))

        var opus = info
        opus.audio?.codec = "opus"
        #expect(!SmartRenderPlanner.canCopyAudio(opus, edit: EditModel(ranges: [range(0, through: 23)], defaultFade: .zero)))
        for codec in ["aac", "alac", "mp3", "ac3", "eac3"] {
            var copyable = info
            copyable.audio?.codec = codec
            #expect(SmartRenderPlanner.canCopyAudio(copyable, edit: EditModel(ranges: [range(0, through: 23)], defaultFade: .zero)))
        }
    }

    @Test func passthroughIgnoresTheDefaultFadeButKeepsAddedAdjustments() {
        let info = exportInfo()
        // Default settings: the 20 ms default fade, 0 dB everywhere, no overrides. Copied.
        let defaults = EditModel(ranges: [range(0, through: 23), range(48, through: 71)])
        #expect(defaults.defaultFade == EditModel.standardFade)
        #expect(SmartRenderPlanner.hasAudioAdjustments(defaults))
        #expect(SmartRenderPlanner.passthroughAudio(info, edit: defaults) == .copy)
        #expect(SmartRenderPlanner.canCopyAudio(info, edit: defaults))
        let passthrough = SmartRenderPlanner.passthroughEdit(defaults)
        #expect(passthrough.defaultFade == .zero)
        #expect(passthrough.ranges == defaults.ranges)
        #expect(passthrough.ranges.allSatisfy { passthrough.effectiveFadeIn(of: $0) == .zero && passthrough.effectiveFadeOut(of: $0) == .zero })

        // A per-range fade override, a range gain or the master gain: encoded once to AAC.
        var fade = defaults
        fade.setFade(.end, ofRange: fade.ranges[1].id, to: t(1, 10))
        #expect(SmartRenderPlanner.passthroughAudio(info, edit: fade) == .encodeAdjustments)
        #expect(SmartRenderPlanner.passthroughEdit(fade).effectiveFadeOut(of: fade.ranges[1]) == t(1, 10))
        #expect(SmartRenderPlanner.passthroughEdit(fade).effectiveFadeIn(of: fade.ranges[1]) == .zero)
        var gain = defaults
        gain.setGain(Decibels(-6), ofRange: gain.ranges[0].id)
        #expect(SmartRenderPlanner.passthroughAudio(info, edit: gain) == .encodeAdjustments)
        var master = defaults
        master.setMasterGain(Decibels(2))
        #expect(SmartRenderPlanner.passthroughAudio(info, edit: master) == .encodeAdjustments)
        // An explicit 0 ms override is no adjustment.
        var zero = defaults
        zero.setFade(.start, ofRange: zero.ranges[0].id, to: .zero)
        #expect(SmartRenderPlanner.passthroughAudio(info, edit: zero) == .copy)

        // A codec Apple players can't take from MP4 is encoded whatever the adjustments.
        var opus = info
        opus.audio?.codec = "opus"
        #expect(SmartRenderPlanner.passthroughAudio(opus, edit: defaults) == .encodeCodec("opus"))
        #expect(SmartRenderPlanner.passthroughAudio(opus, edit: gain) == .encodeCodec("opus"))
        #expect(SmartRenderPlanner.passthroughAudio(exportInfo(audio: false), edit: defaults) == PassthroughAudio.none)
    }

    /// AAC packets of 1024 samples at 48 kHz from 0 to `count`.
    func aac(_ count: Int64, from start: Int64 = 0) -> [SmartRenderPlanner.AudioPacket] {
        (start..<count).map { .init(pts: $0 * 1024, duration: 1024) }
    }

    @Test func copiedAudioStartsAtTheNearestPacketAndNeverDriftsMoreThanHalfAPacket() throws {
        let timeBase = t(1, 48000)
        // Twenty ranges of 5 frames at 24 fps (10 000 samples, 9.77 packets each), 1 s apart.
        let spans = (0..<20).map { (start: t(Int64($0) * 24 + 5, 24), duration: t(5, 24)) }
        let runs = try #require(SmartRenderPlanner.audioRuns(packets: aac(2000), timeBase: timeBase, spans: spans))
        var written: Int64 = 0
        var target: Int64 = 0
        for (run, span) in zip(runs, spans) {
            let start = span.start.value * 48000 / Int64(span.start.timescale)
            #expect(abs(run.firstPTS - start) <= 512)
            #expect(run.firstPTS % 1024 == 0)
            #expect(run.endPTS - run.firstPTS == Int64(run.packetCount) * 1024)
            written += run.endPTS - run.firstPTS
            target += 10_000
            #expect(abs(written - target) <= 512)
        }
    }

    @Test func audioThatDoesntCoverARangeIsEncodedInstead() {
        let timeBase = t(1, 48000)
        let span = [(start: t(1, 1), duration: t(1, 1))]
        // Audio starts 0.5 s late.
        #expect(SmartRenderPlanner.audioRuns(packets: aac(200, from: 70), timeBase: timeBase, spans: span) == nil)
        // A gap inside the range.
        let gapped = aac(60) + aac(200, from: 70)
        #expect(SmartRenderPlanner.audioRuns(packets: gapped, timeBase: timeBase, spans: span) == nil)
        // Audio ends 0.2 s before the range does (not just at the end of the stream).
        #expect(SmartRenderPlanner.audioRuns(packets: aac(84), timeBase: timeBase, spans: span) == nil)
        #expect(SmartRenderPlanner.audioRuns(packets: [], timeBase: timeBase, spans: span) == nil)
    }

    @Test func theLastRangeMayEndUpToTwoPacketsShortWhereTheSourceAudioEnds() throws {
        let timeBase = t(1, 48000)
        let span = [(start: t(1, 1), duration: t(1, 1))]
        // 2 s of video; the audio stream ends 15 ms early, as encoders often leave it.
        let runs = try #require(SmartRenderPlanner.audioRuns(packets: aac(93), timeBase: timeBase, spans: span))
        #expect(runs.first?.endPTS == Int64(95_232))
        #expect(SmartRenderPlanner.audioRuns(packets: aac(90), timeBase: timeBase, spans: span) == nil)
    }

    // MARK: Snap to keyframes

    @Test func snappingWidensRangesToWholeGOPsAndMergesOverlaps() throws {
        let source = source()
        let edit = EditModel(
            ranges: [
                KeepRange(start: t(5, 24), end: t(32, 24), gain: Decibels(-3), fadeIn: t(1, 10)),
                KeepRange(start: t(34, 24), end: t(41, 24), fadeOut: t(1, 5)),
                range(48, through: 59),
                range(81, through: 90),
            ],
            masterGain: Decibels(2), defaultFade: .zero
        )
        let snapped = SmartRenderPlanner.snappedToKeyframes(edit, source: source)
        #expect(snapped.ranges.map(\.start) == [t(0, 24), t(48, 24), t(72, 24)])
        #expect(snapped.ranges.map(\.end) == [t(48, 24), t(60, 24), t(96, 24)])
        // The merged range keeps the first range's identity, gain and fade-in, and the later fade-out.
        #expect(snapped.ranges[0].id == edit.ranges[0].id)
        #expect(snapped.ranges[0].gain == Decibels(-3))
        #expect(snapped.ranges[0].fadeIn == t(1, 10))
        #expect(snapped.ranges[0].fadeOut == t(1, 5))
        #expect(snapped.masterGain == Decibels(2))
        #expect(snapped.defaultFade == .zero)
        let segments = try SmartRenderPlanner.segments(source: source, edit: snapped)
        #expect(segments.allSatisfy { $0.kind == .copy })
        #expect(SmartRenderPlanner.snappedToKeyframes(snapped, source: source) == snapped)
    }

    // MARK: Commands

    func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }

    @Test func reencodedSegmentsMatchTheSourceAndShiftTheirDecodeTimes() throws {
        let source = source(level: 31)
        let segment = try #require(try SmartRenderPlanner.segments(source: source, edit: EditModel(ranges: [range(30, through: 40)])).first)
        let encoder = try SmartRenderEncoder.matching(source.info).get()
        let output = URL(filePath: "/tmp/work/video-0000.ts")
        let arguments = PassthroughCommands.encodeSegment(segment, source: source, encoder: encoder, dtsShift: 1024, output: output)
        #expect(arguments.contains(["-copyts", "-noautorotate"]))
        #expect(arguments.contains(["-ss", "0.25", "-t", "1.958333"]))
        #expect(value(after: "-filter_complex", in: arguments) == "[0:0]settb=1/12288,trim=start_pts=15360:end_pts=20992,setpts=PTS-STARTPTS,format=yuv420p,setparams=color_primaries=bt709[v]")
        #expect(value(after: "-c:v", in: arguments) == "h264_videotoolbox")
        #expect(value(after: "-profile:v", in: arguments) == "high")
        #expect(value(after: "-level", in: arguments) == "3.1")
        #expect(value(after: "-bf", in: arguments) == "0")
        #expect(arguments.contains(["-fps_mode", "passthrough", "-enc_time_base:v", "filter"]))
        #expect(value(after: "-bsf:v", in: arguments) == "setts=dts=DTS-1024")
        #expect(arguments.suffix(3) == ["-f", "mpegts", output.path])
        let unshifted = PassthroughCommands.encodeSegment(segment, source: source, encoder: encoder, dtsShift: 0, output: output)
        #expect(!unshifted.contains("-bsf:v"))
    }

    @Test func copiedSegmentsKeepExactlyTheirPackets() throws {
        let source = source()
        let segment = try #require(try SmartRenderPlanner.segments(source: source, edit: EditModel(ranges: [range(24, through: 47)])).first)
        #expect(segment.kind == .copy)
        let arguments = PassthroughCommands.copySegment(segment, source: source, limitDTS: 23552, output: URL(filePath: "/w/v.ts"))
        #expect(arguments.contains(["-map", "0:0", "-c", "copy"]))
        #expect(!arguments.contains("-ss"))
        #expect(value(after: "-bsf:v", in: arguments)
            == "noise=drop='lt(pts*tb\\,0.999959310)+gte(pts*tb\\,1.999959310)+gte(dts*tb\\,1.916625977)'")
        #expect(arguments.suffix(3) == ["-f", "mpegts", "/w/v.ts"])
        let toEnd = PassthroughCommands.copySegment(segment, source: source, limitDTS: nil, output: URL(filePath: "/w/v.ts"))
        #expect(value(after: "-bsf:v", in: toEnd)?.contains("dts") == false)
    }

    @Test func keyframeAndPacketProbesAndTheirParsing() {
        let source = source()
        let arguments = PassthroughCommands.keyframeTimingProbe([12288, 24576], source: source)
        #expect(value(after: "-read_intervals", in: arguments) == "1.000040690%+#1,2.000040690%+#1")
        #expect(PassthroughCommands.parseKeyframeTiming(["12288,11264", "24576,N/A", "junk"]) == [12288: 11264])
        // 2 frames at 24 fps in MPEG-TS ticks, back in the source timebase.
        #expect(PassthroughCommands.decodeDelay(firstPacket: ["133500,126000"], timeBase: t(1, 12288)) == 1024)
        #expect(PassthroughCommands.decodeDelay(firstPacket: ["171000,163530"], timeBase: t(1, 1000)) == 83)
        #expect(PassthroughCommands.decodeDelay(firstPacket: ["N/A,N/A"], timeBase: t(1, 1000)) == nil)

        let edit = EditModel(ranges: [range(24, through: 47)], defaultFade: .zero)
        let audio = PassthroughCommands.audioPacketProbe(source: source, edit: edit) ?? []
        #expect(value(after: "-select_streams", in: audio) == "1")
        #expect(value(after: "-read_intervals", in: audio) == "0%3")
        #expect(PassthroughCommands.parseAudioPackets(["2048,1024", "1024,1024", "1024,1024", "x"]) == [
            .init(pts: 1024, duration: 1024), .init(pts: 2048, duration: 1024),
        ])
    }

    @Test func audioIsCopiedPerRangeOrEncodedOnce() throws {
        let source = source()
        let run = SmartRenderPlanner.AudioRun(firstPTS: 48128, endPTS: 96256, packetCount: 47)
        let copy = try #require(PassthroughCommands.copyAudio(run, source: source, timeBase: t(1, 48000), output: URL(filePath: "/w/a.mov")))
        #expect(copy.contains(["-map", "0:1", "-c", "copy"]))
        #expect(value(after: "-bsf:a", in: copy) == "noise=drop='lt(pts*tb\\,1.002656250)+gte(pts*tb\\,2.005322917)'")
        #expect(copy.suffix(3) == ["-f", "mov", "/w/a.mov"])

        let edit = EditModel(ranges: [range(24, through: 47)])
        let encode = try PassthroughCommands.encodeAudio(source: source, edit: edit, output: URL(filePath: "/w/a.m4a"))
        #expect(!encode.arguments.contains("-c:v"))
        #expect(value(after: "-c:a", in: encode.arguments) == "aac_at")
        #expect(value(after: "-filter_complex", in: encode.arguments)?.contains("afade=t=in") == true)
        #expect(encode.duration == edit.duration)
    }

    @Test func segmentsAreJoinedWithTheConcatDemuxerAndTagged() {
        #expect(PassthroughCommands.concatList([("video-0000.ts", t(7, 24)), ("it's.ts", t(1, 1))]) == """
        ffconcat version 1.0
        file 'video-0000.ts'
        duration 0.291667
        file 'it'\\''s.ts'
        duration 1

        """)
        let source = source(codec: "hevc", profile: "Main")
        let list = URL(filePath: "/w/video.ffconcat")
        let withAudio = PassthroughCommands.remux(
            videoList: list, audio: .concat(URL(filePath: "/w/audio.ffconcat")), source: source, codec: .hevc, container: .mp4,
            rotation: 90, output: URL(filePath: "/w/output")
        )
        #expect(withAudio.firstIndex(of: "-display_rotation:v:0")! < withAudio.firstIndex(of: "-i")!)
        #expect(value(after: "-display_rotation:v:0", in: withAudio) == "90")
        #expect(withAudio.contains(["-f", "concat", "-i", "/w/video.ffconcat"]))
        #expect(withAudio.contains(["-f", "concat", "-i", "/w/audio.ffconcat"]))
        #expect(withAudio.contains(["-map", "0:v:0", "-map", "1:a:0", "-map_metadata", "2", "-map_chapters", "-1", "-c", "copy"]))
        #expect(value(after: "-tag:v", in: withAudio) == "hvc1")
        #expect(withAudio.contains(["-movflags", "+faststart"]))
        #expect(withAudio.suffix(3) == ["-f", "mp4", "/w/output"])

        let videoOnly = PassthroughCommands.remux(
            videoList: list, audio: .none, source: source, codec: .h264, container: .mov, output: URL(filePath: "/w/output")
        )
        #expect(value(after: "-map_metadata", in: videoOnly) == "1")
        #expect(value(after: "-tag:v", in: videoOnly) == "avc1")
        #expect(!videoOnly.contains("-movflags"))
        #expect(videoOnly.suffix(3) == ["-f", "mov", "/w/output"])
    }

    // MARK: Validation

    func probeJSON(codec: String = "h264", tag: String = "avc1", frames: String = "24", duration: String = "1.000000",
                   audioStart: String = "0.000000", audioDuration: String = "0.997333", width: Int = 1920,
                   sideData: String = "[]") -> String {
        """
        {"streams": [
          {"index": 0, "codec_type": "video", "codec_name": "\(codec)", "codec_tag_string": "\(tag)",
           "nb_read_frames": "\(frames)", "start_time": "0.000000", "duration": "\(duration)",
           "width": \(width), "height": 1080, "side_data_list": \(sideData)},
          {"index": 1, "codec_type": "audio", "codec_name": "aac", "codec_tag_string": "mp4a",
           "start_time": "\(audioStart)", "duration": "\(audioDuration)"}
        ], "format": {"duration": "1.000000"}}
        """
    }

    let expectation = PassthroughCommands.Expectation(
        codec: "h264", codecTag: "avc1", frameCount: 24, duration: t(1, 1), frameDuration: t(1, 24), hasAudio: true,
        audioTolerance: 1.0 / 24, geometry: .init(width: 1920, height: 1080, displayMatrix: PassthroughCommands.VideoGeometry.identity, rotation: nil)
    )

    @Test func aValidOutputHasNoProblems() {
        #expect(PassthroughCommands.problems(probeJSON: probeJSON(), errors: [], expected: expectation).isEmpty)
        #expect(PassthroughCommands.problems(probeJSON: probeJSON(duration: "1.041666", audioDuration: "1.03"), errors: [], expected: expectation).isEmpty)
    }

    @Test func validationRejectsChangedDimensionsOrDisplayMatrix() throws {
        let rotated = #"[{"side_data_type":"Display Matrix","rotation":90,"displaymatrix":"\n00000000: 0 -65536 0\n00000001: 65536 0 0\n00000002: 0 0 1073741824\n"}]"#
        let source = try #require(PassthroughCommands.sourceGeometry(probeJSON(sideData: rotated)))
        #expect(source.rotation == 90)
        var expected = expectation
        expected.geometry = source
        #expect(PassthroughCommands.problems(probeJSON: probeJSON(sideData: rotated), errors: [], expected: expected).isEmpty)
        #expect(PassthroughCommands.problems(probeJSON: probeJSON(width: 1080, sideData: rotated), errors: [], expected: expected)
                == ["The video dimensions differ from the source."])
        #expect(PassthroughCommands.problems(probeJSON: probeJSON(), errors: [], expected: expected)
                == ["The video display transform differs from the source."])
        let translated = rotated.replacingOccurrences(of: "0 0 1073741824", with: "65536 0 1073741824")
        #expect(PassthroughCommands.problems(probeJSON: probeJSON(sideData: translated), errors: [], expected: expected)
                == ["The video display transform differs from the source."])
    }

    @Test func validationReportsEachProblem() {
        func problems(_ json: String, errors: [String] = [], expected: PassthroughCommands.Expectation? = nil) -> [String] {
            PassthroughCommands.problems(probeJSON: json, errors: errors, expected: expected ?? expectation)
        }
        #expect(problems(probeJSON(), errors: ["[h264 @ 0x1] non-existing PPS 0 referenced"]).first?.contains("decode cleanly") == true)
        #expect(problems(probeJSON(frames: "22")) == ["22 frames decoded instead of 24."])
        #expect(problems(probeJSON(tag: "hev1")) == ["The video is tagged hev1 instead of avc1."])
        #expect(problems(probeJSON(codec: "hevc")) == ["The video is hevc instead of h264."])
        #expect(problems(probeJSON(duration: "1.090000")).first?.contains("lasts 1.09 s") == true)
        #expect(problems(probeJSON(audioStart: "0.2")) == ["The audio is out of step with the video."])
        #expect(problems(probeJSON(audioDuration: "0.8")) == ["The audio is out of step with the video."])
        #expect(problems("{}") == ["The exported file has no readable video."])

        var unindexed = expectation
        unindexed.frameCount = nil
        #expect(problems(probeJSON(frames: "25"), expected: unindexed).isEmpty)
        #expect(problems(probeJSON(frames: "20"), expected: unindexed) == ["20 frames decoded for 1 s."])
        var silent = expectation
        silent.hasAudio = true
        let noAudio = #"{"streams": [{"codec_type": "video", "codec_name": "h264", "codec_tag_string": "avc1", "nb_read_frames": "24", "start_time": "0", "duration": "1", "width": 1920, "height": 1080}]}"#
        #expect(problems(noAudio, expected: silent) == ["The exported file has no audio."])
    }
}
