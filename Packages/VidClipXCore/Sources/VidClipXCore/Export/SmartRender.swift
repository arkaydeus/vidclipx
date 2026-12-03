import Foundation

/// One piece of a passthrough export's video (spec §6): re-encoded near a cut, or copied
/// between keyframes.
public struct SmartRenderSegment: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        /// Re-encoded with VideoToolbox, matched to the source.
        case encode
        /// Stream-copied, from a keyframe to a keyframe (or the end of the stream).
        case copy
    }

    public var kind: Kind
    /// The keep-range this segment belongs to.
    public var range: Int
    /// The first frame's presentation timestamp in the source's video timebase.
    public var firstPTS: Int64
    /// The presentation timestamp after the last frame (exclusive).
    public var limitPTS: Int64
    /// The number of frames, when the source's frame timestamps are known.
    public var frameCount: Int?
    /// The segment's length on the edit timeline. Segments of a range add up to its duration.
    public var duration: RationalTime
}

/// Plans a passthrough (smart render) export (spec §4.7, §6). Everything here is pure; the
/// engine runs the steps and feeds back what it measures with ffprobe.
public enum SmartRenderPlanner {
    /// A piece of one keep-range in source timestamps, before durations are attached.
    struct Piece: Sendable, Hashable {
        var kind: SmartRenderSegment.Kind
        var first: Int64
        var limit: Int64
    }

    /// Splits the frames `[first, limit)` at the keyframes (spec §6):
    /// - `K1` is the first keyframe at or after `first`; `Kn` is the last keyframe at or before
    ///   `limit`. The end of the stream counts as a keyframe boundary, because nothing after it
    ///   can depend on the frames before it.
    /// - Head `[first, K1)` is re-encoded, middle `[K1, Kn)` copied, tail `[Kn, limit)` re-encoded.
    /// - No head when `first` is a keyframe, no tail when `limit` is a keyframe or the end of the
    ///   stream, and the whole range is re-encoded when it contains no keyframe. Re-encoded pieces
    ///   that touch (a range with a single keyframe) are one piece.
    static func pieces(first: Int64, limit: Int64, keyframes: [Int64], endOfStream: Int64?) -> [Piece] {
        guard first < limit else { return [] }
        let firstIndex = lowerBound(of: first, in: keyframes)
        guard firstIndex < keyframes.count, keyframes[firstIndex] < limit else {
            return [Piece(kind: .encode, first: first, limit: limit)]
        }
        let k1 = keyframes[firstIndex]
        let reachesEnd = endOfStream.map { limit >= $0 } ?? false
        let kn = reachesEnd ? limit : keyframes[lowerBound(of: limit + 1, in: keyframes) - 1]

        var pieces: [Piece] = []
        if k1 < kn {
            if first < k1 { pieces.append(Piece(kind: .encode, first: first, limit: k1)) }
            pieces.append(Piece(kind: .copy, first: k1, limit: kn))
            if kn < limit { pieces.append(Piece(kind: .encode, first: kn, limit: limit)) }
        } else {
            // One keyframe and no later boundary: head and tail meet, so nothing is copied.
            pieces.append(Piece(kind: .encode, first: first, limit: limit))
        }
        return pieces
    }

    /// The video segments for `edit`, in output order.
    public static func segments(source: ExportSource, edit: EditModel) throws -> [SmartRenderSegment] {
        guard let video = source.info.video, let timeBase = video.timeBase else {
            throw ExportError.modeUnavailable("Passthrough needs a video source.")
        }
        let frames = source.framePTS
        let endOfStream = frames?.last.map { $0 + 1 }
        var segments: [SmartRenderSegment] = []
        for (index, range) in edit.ranges.enumerated() {
            let first = source.videoBoundary(at: range.start, in: timeBase)
            let limit = source.videoBoundary(at: range.end, in: timeBase)
            for piece in pieces(first: first, limit: limit, keyframes: source.keyframePTS, endOfStream: endOfStream) {
                let start = piece.first == first ? range.start : source.editTime(ofPTS: piece.first, in: timeBase)
                let end = piece.limit == limit ? range.end : source.editTime(ofPTS: piece.limit, in: timeBase)
                segments.append(SmartRenderSegment(
                    kind: piece.kind, range: index, firstPTS: piece.first, limitPTS: piece.limit,
                    frameCount: frames.map { lowerBound(of: piece.limit, in: $0) - lowerBound(of: piece.first, in: $0) },
                    duration: end - start
                ))
            }
        }
        return segments
    }

    /// Why this source's passthrough can't be exported as planned, so the user has to pick a
    /// fallback (Snap to keyframes or Full re-encode); nil when it can go ahead.
    public static func blocker(for segments: [SmartRenderSegment], info: MediaInfo) -> String? {
        let encodes = segments.contains { $0.kind == .encode }
        let copies = segments.contains { $0.kind == .copy }
        guard encodes else { return nil }
        if case let .failure(reason) = SmartRenderEncoder.matching(info) { return reason.message }
        if info.video?.codec == "hevc", copies {
            // `hvc1` keeps parameter sets only in the sample description. Apple's decoder ignores
            // the copied video's own parameter sets, so the re-encoded cuts and the copied middle
            // can't share one track (docs/DECISIONS.md, M5).
            return "Apple players can’t play HEVC that mixes copied video with video re-encoded at the cuts."
        }
        return nil
    }

    /// The Snap to keyframes fallback (spec §6): each range starts at the keyframe at or before
    /// its first frame and ends at the keyframe at or after its end (or the end of the video), so
    /// the whole export is stream-copied, losslessly. Ranges that come to overlap are merged,
    /// keeping the earlier range's identity, gain and fade-in and the later one's fade-out.
    public static func snappedToKeyframes(_ edit: EditModel, source: ExportSource) -> EditModel {
        guard let timeBase = source.info.video?.timeBase, let firstKeyframe = source.keyframePTS.first else { return edit }
        let keyframes = source.keyframePTS
        let endOfStream = source.framePTS?.last.map { $0 + 1 }
        var snapped: [KeepRange] = []
        for range in edit.ranges {
            var moved = range
            let first = source.videoBoundary(at: range.start, in: timeBase)
            let limit = source.videoBoundary(at: range.end, in: timeBase)
            let before = lowerBound(of: first + 1, in: keyframes) - 1
            let start = before >= 0 ? keyframes[before] : firstKeyframe
            if start != first { moved.start = source.editTime(ofPTS: start, in: timeBase) }
            let after = lowerBound(of: limit, in: keyframes)
            if after < keyframes.count {
                if keyframes[after] != limit { moved.end = source.editTime(ofPTS: keyframes[after], in: timeBase) }
            } else if endOfStream.map({ limit < $0 }) ?? true, let videoEnd = source.videoEnd, videoEnd > moved.end {
                moved.end = videoEnd
            }
            guard moved.end > moved.start else { continue }
            if let last = snapped.last, moved.start < last.end {
                snapped[snapped.count - 1].end = max(last.end, moved.end)
                if moved.end >= last.end { snapped[snapped.count - 1].fadeOut = moved.fadeOut }
            } else {
                snapped.append(moved)
            }
        }
        return EditModel(ranges: snapped, masterGain: edit.masterGain, defaultFade: edit.defaultFade)
    }

    // MARK: Audio

    /// Whether the edit changes the audio: any gain or fade.
    public static func hasAudioAdjustments(_ edit: EditModel) -> Bool {
        edit.masterGain != .unity || edit.ranges.contains { range in
            range.gain != .unity || edit.effectiveFadeIn(of: range) > .zero || edit.effectiveFadeOut(of: range) > .zero
        }
    }

    /// Whether the source's audio may be copied (spec §12): no adjustments, and a codec Apple
    /// players decode from MP4 and MOV (AAC, ALAC, MP3, AC-3, E-AC-3).
    public static func canCopyAudio(_ info: MediaInfo, edit: EditModel) -> Bool {
        guard let audio = info.audio else { return false }
        return IngestPlanner.appleAudioCodecs.contains(audio.codec) && !hasAudioAdjustments(edit)
    }

    /// An audio packet: its timestamp and duration in the stream's timebase.
    public struct AudioPacket: Sendable, Hashable {
        public var pts: Int64
        public var duration: Int64

        public init(pts: Int64, duration: Int64) {
            self.pts = pts
            self.duration = duration
        }

        var end: Int64 { pts + duration }
    }

    /// The copied audio packets of one keep-range: `[firstPTS, endPTS)` in the stream timebase.
    public struct AudioRun: Sendable, Hashable {
        public var firstPTS: Int64
        public var endPTS: Int64
        public var packetCount: Int
    }

    /// Picks whole audio packets for each range so the joined audio stays within half a packet
    /// of the joined video at every join (no drift across ranges). Each range starts at the
    /// packet whose start is nearest the range's start. Nil when a range isn't covered by
    /// contiguous packets (the audio starts late, ends early or has a gap): it is encoded then.
    /// Only where the source's audio stream ends may the last range fall up to two packets short.
    ///
    /// `spans` are the ranges in source seconds (`start` on the audio's own timestamps) with
    /// their lengths on the edit timeline.
    public static func audioRuns(
        packets: [AudioPacket], timeBase: RationalTime, spans: [(start: RationalTime, duration: RationalTime)]
    ) -> [AudioRun]? {
        let packets = packets.filter { $0.duration > 0 }.sorted { $0.pts < $1.pts }
        guard !packets.isEmpty, timeBase.value > 0 else { return nil }
        // All arithmetic in units of 1/(timescale) of the audio timebase, as exact integers.
        func ticks(_ time: RationalTime) -> Int128 {
            let numerator = Int128(time.value) * Int128(timeBase.timescale)
            let denominator = Int128(time.timescale) * Int128(timeBase.value)
            return (numerator * 2 + (numerator >= 0 ? denominator : -denominator)) / (denominator * 2)
        }
        let starts = packets.map(\.pts)
        let longest = Int128(packets.map(\.duration).max() ?? 0)
        var runs: [AudioRun] = []
        var written: Int128 = 0
        var target: Int128 = 0
        for span in spans {
            let start = ticks(span.start)
            target += ticks(span.duration)
            // The packet whose start is nearest the range start.
            var index = lowerBound(of: Int64(clamping: start), in: starts)
            if index == packets.count
                || (index > 0 && start - Int128(starts[index - 1]) <= Int128(starts[index]) - start) {
                index -= 1
            }
            guard index >= 0, abs(Int128(starts[index]) - start) * 2 <= Int128(packets[index].duration) else { return nil }
            let first = packets[index].pts
            var end = first
            var count = 0
            while index < packets.count, packets[index].pts == end {
                let packet = packets[index]
                // Stop when this packet would overshoot the joined video by more than half of it.
                if count > 0, (written + Int128(end - first) + Int128(packet.duration) - target) * 2 > Int128(packet.duration) { break }
                end = packet.end
                count += 1
                index += 1
            }
            written += Int128(end - first)
            // Where the source's audio itself ends before the video, the copy may end up to two
            // packets short, as the source does.
            let shortfallAllowed = index == packets.count ? longest * 4 : longest
            guard count > 0, written <= target || (written - target) * 2 <= longest,
                  written >= target || (target - written) * 2 <= shortfallAllowed else { return nil }
            runs.append(AudioRun(firstPTS: first, endPTS: end, packetCount: count))
        }
        return runs
    }

    // MARK: Helpers

    static func lowerBound(of value: Int64, in sorted: [Int64]) -> Int {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = low + (high - low) / 2
            if sorted[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// VideoToolbox settings that match the source for re-encoded cuts (spec §6): codec, profile,
/// level, resolution (unchanged: no scaling), pixel format, colour tags and frame rate
/// (the source's own frame timestamps pass through).
public struct SmartRenderEncoder: Sendable, Hashable {
    public struct Unsupported: Error, Sendable, Hashable {
        public var message: String
    }

    public var codec: ExportCodec
    /// The VideoToolbox `-profile` value.
    public var profile: String
    /// The VideoToolbox `-level` value (H.264 only); nil lets the encoder choose.
    public var level: String?
    /// The pixel format fed to the encoder.
    public var pixelFormat: String
    /// A `setparams` filter that tags the frames with the source's colour primaries, transfer,
    /// matrix and range (nil when ffprobe reports none). The encoder takes its colour tags from the
    /// frames, so tagging them is what reaches the re-encoded cuts' VUI.
    public var colorFilter: String?

    /// VideoToolbox's H.264 levels (`level_idc`). 1.3 is only allowed with Baseline profiles.
    static let h264Levels = [13, 30, 31, 32, 40, 41, 42, 50, 51, 52]
    /// A constant quality that keeps the re-encoded frames close to the copied ones.
    static let quality = 80

    public static func matching(_ info: MediaInfo) -> Result<SmartRenderEncoder, Unsupported> {
        guard let video = info.video else { return .failure(Unsupported(message: "Passthrough needs a video source.")) }
        let stream = info.probe.streams.first { $0.index == video.streamIndex }
        let profileName = video.profile ?? ""
        let pixelFormat = video.pixelFormat ?? "yuv420p"
        let codec: ExportCodec
        let profile: String
        let encoderFormat: String
        var level: String?
        switch video.codec {
        case "h264":
            codec = .h264
            let profiles = [
                "Constrained Baseline": "constrained_baseline", "Baseline": "baseline", "Main": "main",
                "Extended": "extended", "High": "high", "Constrained High": "constrained_high",
            ]
            guard let match = profiles[profileName] else {
                return .failure(Unsupported(message: "VideoToolbox can’t encode H.264 \(profileName.isEmpty ? "of this profile" : profileName) to match the source at the cuts."))
            }
            guard ["yuv420p", "yuvj420p", "nv12"].contains(pixelFormat) else {
                return .failure(Unsupported(message: "VideoToolbox can’t encode H.264 in the source’s pixel format (\(pixelFormat)) to match it at the cuts."))
            }
            profile = match
            encoderFormat = "yuv420p"
            if let sourceLevel = stream?.level, sourceLevel > 0 {
                let baseline = match.hasSuffix("baseline")
                level = h264Levels.first { $0 >= sourceLevel && ($0 != 13 || baseline) }
                    .map { "\($0 / 10).\($0 % 10)" }
            }
        case "hevc":
            codec = .hevc
            switch (profileName, pixelFormat) {
            case ("Main", "yuv420p"), ("Main", "yuvj420p"), ("Main", "nv12"):
                profile = "main"
                encoderFormat = "yuv420p"
            case ("Main 10", "yuv420p10le"), ("Main 10", "p010le"), ("Main 10", "yuv420p"):
                profile = "main10"
                encoderFormat = "p010le"
            default:
                return .failure(Unsupported(message: "VideoToolbox can’t encode HEVC \(profileName.isEmpty ? "of this profile" : profileName) (\(pixelFormat)) to match the source at the cuts."))
            }
        default:
            return .failure(Unsupported(
                message: "Passthrough needs H.264 or HEVC video. This source is \(ExportMode.displayName(ofCodec: video.codec))."
            ))
        }

        var colors: [String] = []
        func known(_ value: String?) -> String? {
            guard let value, !value.isEmpty, value != "unknown", value != "reserved", value != "unspecified" else { return nil }
            return value
        }
        if let range = known(stream?.colorRange) ?? (pixelFormat == "yuvj420p" ? "pc" : nil) { colors.append("range=\(range)") }
        if let primaries = known(stream?.colorPrimaries) { colors.append("color_primaries=\(primaries)") }
        if let transfer = known(stream?.colorTransfer) { colors.append("color_trc=\(transfer)") }
        if let space = known(stream?.colorSpace) { colors.append("colorspace=\(space)") }
        return .success(SmartRenderEncoder(
            codec: codec, profile: profile, level: level, pixelFormat: encoderFormat,
            colorFilter: colors.isEmpty ? nil : "setparams=" + colors.joined(separator: ":")
        ))
    }
}
