import CoreMedia
import Foundation

/// The file an export reads: always the original (spec §4.3), never the preview proxy or remux.
public struct ExportSource: Sendable, Hashable {
    /// The original file.
    public var url: URL
    public var info: MediaInfo
    /// Added to an edit time (on the preview's timeline) to get the time ffmpeg's filters see
    /// for the original: its timestamps minus the container's start time. Zero unless the
    /// preview and the original place their first video frame differently.
    public var timelineOffset: RationalTime
    public var fingerprint: SourceFingerprint?
    /// The video's keyframes as raw presentation timestamps in its stream timebase, ascending
    /// (spec §6). Passthrough plans its segments from these.
    public var keyframePTS: [Int64]
    /// Every video frame's presentation timestamp in the stream timebase, ascending, when known.
    /// Passthrough uses it to count frames and to recognise the end of the stream.
    public var framePTS: [Int64]?
    /// Where the video ends on the edit timeline; Snap to keyframes moves an end there when no
    /// keyframe follows it.
    public var videoEnd: RationalTime?
    private var originalPresentationPTS: [Int64]?
    private var previewPresentationTimes: [RationalTime]?

    public init(
        url: URL, info: MediaInfo, timelineOffset: RationalTime = .zero, fingerprint: SourceFingerprint? = nil,
        keyframePTS: [Int64] = [], framePTS: [Int64]? = nil, videoEnd: RationalTime? = nil
    ) {
        self.url = url
        self.info = info
        self.timelineOffset = timelineOffset
        self.fingerprint = fingerprint
        self.keyframePTS = keyframePTS
        self.framePTS = framePTS
        self.videoEnd = videoEnd
    }

    /// The original behind an opened source, aligned with the preview the edit was made on.
    public init(media: IngestedMedia) {
        var offset = RationalTime.zero
        if let firstPTS = media.keyframes.firstPresentationPTS,
           let firstPreview = media.record.previewTiming?.videoFrameTimes.first {
            let containerStart = media.info.probe.format?.startTime.flatMap { RationalTime(decimalSeconds: $0) } ?? .zero
            offset = media.keyframes.time(ofPTS: firstPTS) - containerStart - firstPreview
        }
        self.init(url: media.source, info: media.info, timelineOffset: offset, fingerprint: media.record.fingerprint)
        if media.keyframes.timeBase == media.info.video?.timeBase {
            keyframePTS = media.keyframes.keyframePTS
            framePTS = media.keyframes.presentationPTS
        }
        videoEnd = media.record.previewTiming?.videoEnd ?? media.duration
        if let times = media.record.previewTiming?.videoFrameTimes,
           let points = media.keyframes.presentationPTS, times.count == points.count,
           media.keyframes.timeBase == media.info.video?.timeBase {
            previewPresentationTimes = times
            originalPresentationPTS = points
        }
    }

    var containerStart: RationalTime {
        info.probe.format?.startTime.flatMap(RationalTime.init(decimalSeconds:)) ?? .zero
    }

    func videoBoundary(at time: RationalTime, in timeBase: RationalTime) -> Int64 {
        if let times = previewPresentationTimes, let points = originalPresentationPTS {
            var low = 0
            var high = times.count
            while low < high {
                let middle = low + (high - low) / 2
                if times[middle] < time { low = middle + 1 } else { high = middle }
            }
            if low < points.count { return points[low] }
            if let last = points.last, last < .max { return last + 1 }
        }
        // When a source has no one-to-one packet map, resolve rounding within one source
        // tick. A nominal-frame tolerance can cross adjacent frames on a VFR timeline.
        let original = time + timelineOffset + containerStart
        let numerator = Int128(original.value) * Int128(timeBase.timescale)
        let denominator = Int128(original.timescale) * Int128(timeBase.value)
        let adjustment = numerator >= 0 ? denominator / 2 : -denominator / 2
        return Int64(clamping: (numerator + adjustment) / denominator)
    }

    /// The edit-timeline time of the source frame presented at `pts` (the inverse of
    /// `videoBoundary`): exact for frames of the preview's packet map, otherwise converted
    /// through the timeline offset.
    func editTime(ofPTS pts: Int64, in timeBase: RationalTime) -> RationalTime {
        if let times = previewPresentationTimes, let points = originalPresentationPTS {
            var low = 0
            var high = points.count
            while low < high {
                let middle = low + (high - low) / 2
                if points[middle] < pts { low = middle + 1 } else { high = middle }
            }
            if low < points.count, points[low] == pts { return times[low] }
        }
        let original = RationalTime(reducing: Int128(pts) * Int128(timeBase.value), over: Int128(timeBase.timescale))
            ?? RationalTime(seconds: Double(pts) * timeBase.seconds, timescale: 1_000_000)
        return original - containerStart - timelineOffset
    }
}

public enum ExportError: Error, Sendable, Hashable, CustomStringConvertible {
    case nothingToExport
    case modeUnavailable(String)
    case destinationIsSource
    case destinationChanged(path: String)
    case sourceChanged
    /// The source can't be found or read: moved, deleted or on a disconnected volume.
    case sourceUnavailable(path: String)
    case cannotCreateFolder(path: String, reason: String)
    case ffmpegFailed(String)
    case missingOutput
    case cannotSave(path: String, reason: String)
    /// Passthrough can't produce a file that passes its checks, or can't match the source at
    /// the cuts. The user picks Snap to keyframes or Full re-encode instead (spec §6).
    case passthroughNeedsFallback(String)

    public var description: String {
        switch self {
        case .nothingToExport:
            "There is nothing to export. Every section was deleted: undo to restore one."
        case let .modeUnavailable(reason):
            reason
        case .destinationIsSource:
            "The export can’t replace the file it is reading. Choose another name or folder."
        case let .destinationChanged(path):
            "The file at \(path) changed after you chose it. Export again to confirm the destination."
        case .sourceChanged:
            "The source was modified on disk after it was opened. Its size or modification date changed, or the file was replaced. Reopen it to export the current version."
        case let .sourceUnavailable(path):
            "VidClipX can’t find or read the source at \(path). Move it back or reconnect its drive, then export again."
        case let .cannotCreateFolder(path, reason):
            "VidClipX couldn’t create the folder \(path): \(reason)"
        case let .ffmpegFailed(details):
            "ffmpeg couldn’t export the clip." + (details.isEmpty ? "" : "\n\n\(details)")
        case .missingOutput:
            "ffmpeg finished without writing the clip."
        case let .cannotSave(path, reason):
            "VidClipX couldn’t save the clip to \(path): \(reason)"
        case let .passthroughNeedsFallback(reason):
            "Passthrough can’t export this clip accurately. \(reason)"
        }
    }
}

/// The ffmpeg invocation for one export.
public struct ExportPlan: Sendable, Hashable {
    public var arguments: [String]
    /// The file ffmpeg writes inside the staging directory.
    public var output: URL
    /// The joined duration of the kept ranges: the output's expected length.
    public var duration: RationalTime
}

/// Builds the ffmpeg arguments for a re-encode export (spec §4.7, §5). Pure, so every option
/// is unit-tested.
///
/// Each range seeks into the original independently. Video keeps its source timestamps until
/// trimming, then moves to its planned position in the edit. Audio uses the same range origin,
/// fills uncovered time with silence and applies gains and fades before the ranges are joined.
public enum ExportPlanner {
    /// How far before each range its input starts, so the cut never depends on seek accuracy.
    static let preroll = RationalTime(value: 1, timescale: 1)
    /// How far past each range its input is read.
    static let postroll = RationalTime(value: 1, timescale: 2)
    static let microsecond = RationalTime(value: 1, timescale: 1_000_000)

    public static func plan(
        source: ExportSource, edit: EditModel, options: ExportOptions, output: URL
    ) throws -> ExportPlan {
        guard !edit.isEmpty else { throw ExportError.nothingToExport }
        guard let codec = options.mode.codec else {
            throw ExportError.modeUnavailable(options.mode.availability(for: source.info).reason ?? "This export mode isn’t available.")
        }
        let info = source.info
        guard info.video != nil || info.audio != nil else {
            throw ExportError.modeUnavailable("This source has no video or audio to export.")
        }

        var arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-copyts"]
        var filters: [String] = []
        var videoInputs: [String] = []
        var audioInputs: [String] = []
        var position = RationalTime.zero

        for (index, range) in edit.ranges.enumerated() {
            let start = range.start + source.timelineOffset + source.containerStart
            let end = start + range.duration
            let seek = seekPoint(before: start - source.containerStart)
            if seek > .zero { arguments += ["-ss", seconds(seek)] }
            arguments += ["-t", seconds(end - source.containerStart - seek + postroll)]
            arguments += MediaProbe.localInputOptions + ["-i", source.url.path]

            if let video = info.video {
                let base = video.timeBase ?? microsecond
                let first = source.videoBoundary(at: range.start, in: base)
                let limit = source.videoBoundary(at: range.end, in: base)
                let output = edit.ranges.count == 1 ? "[vc]" : "[v\(index)]"
                filters.append(
                    "[\(index):\(video.streamIndex)]settb=\(base.value)/\(base.timescale),trim=start_pts=\(first):end_pts=\(limit),"
                        + "settb=AVTB,setpts=PTS-STARTPTS+\(seconds(position))/TB" + output
                )
                videoInputs.append(output)
            }
            if let audio = info.audio {
                var chain = [
                    "atrim=start=\(seconds(start)):end=\(seconds(end))",
                    "asetpts=PTS-(\(seconds(start)))/TB",
                    "aresample=async=1:first_pts=0",
                    "apad=whole_dur=\(seconds(range.duration))",
                    "atrim=duration=\(seconds(range.duration))",
                ]
                if range.gain != .unity { chain.append("volume=\(linear(range.gain))") }
                let fadeIn = edit.effectiveFadeIn(of: range)
                let fadeOut = edit.effectiveFadeOut(of: range)
                if fadeIn > .zero { chain.append("afade=t=in:st=0:d=\(seconds(fadeIn))") }
                if fadeOut > .zero {
                    chain.append("afade=t=out:st=\(seconds(max(.zero, range.duration - fadeOut))):d=\(seconds(fadeOut))")
                }
                let output = "[a\(index)]"
                filters.append("[\(index):\(audio.streamIndex)]" + chain.joined(separator: ",") + output)
                audioInputs.append(output)
            }
            position = position + range.duration
        }

        let hasVideo = info.video != nil
        let hasAudio = info.audio != nil
        if videoInputs.count > 1 {
            filters.append(videoInputs.joined() + "interleave=n=\(videoInputs.count)[vc]")
        }
        if hasAudio {
            filters.append(audioInputs.joined() + "concat=n=\(audioInputs.count):v=0:a=1[ac]")
        }

        let rawDepth = info.probe.streams.first { $0.index == info.video?.streamIndex }?
            .bitsPerRawSample.flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        let highBitDepth = rawDepth.map { $0 > 8 } ?? (info.video?.pixelFormat.map(isHighBitDepth) ?? false)
        let output10Bit = codec == .hevc && highBitDepth
        let fixedRate: FrameRate? = if case let .fixed(rate) = options.frameRate,
            info.video?.frameRate.map({ ExportFrameRate.exceeds(rate, $0) || rate == $0 }) != true {
            rate
        } else {
            nil
        }
        if let video = info.video {
            var chain: [String] = []
            if fixedRate != nil, videoInputs.count > 1 {
                // Interleave gives EOF the previous frame's PTS. Restore the planned end
                // before fps decides how many output frames to emit.
                chain.append("setpts='if(eq(PTS,PREV_INPTS),round(\(seconds(edit.duration))/TB),PTS)'")
            }
            if let scale = scaleFilter(for: options.resolution, video: video) { chain.append(scale) }
            if let fixedRate { chain.append("fps=\(fixedRate)") }
            chain.append("format=\(output10Bit ? "p010le" : "yuv420p")")
            filters.append("[vc]" + chain.joined(separator: ",") + "[vout]")
        }
        if hasAudio {
            let master = edit.masterGain == .unity ? "anull" : "volume=\(linear(edit.masterGain))"
            filters.append("[ac]\(master)[aout]")
        }

        arguments += ["-filter_complex", filters.joined(separator: ";")]
        if hasVideo {
            arguments += ["-map", "[vout]", "-c:v", codec.encoder, "-fps_mode", "passthrough", "-enc_time_base:v", "filter"]
            if fixedRate == nil {
                // Interleave doesn't carry a final frame duration. Set it before muxing so
                // the last frame occupies the rest of the planned edit.
                let duration = seconds(edit.duration)
                arguments += ["-bsf:v", "setts=duration='if(eq(NEXT_DTS,NOPTS),max(1,round(\(duration)/TB)-PTS),DURATION)'"]
            }
            switch options.quality {
            case let .constantQuality(value):
                arguments += ["-q:v", "\(min(max(value, ExportQuality.qualityRange.lowerBound), ExportQuality.qualityRange.upperBound))"]
            case let .bitrate(kilobits):
                arguments += ["-b:v", "\(min(max(kilobits, ExportQuality.bitrateRange.lowerBound), ExportQuality.bitrateRange.upperBound))k"]
            }
            switch codec {
            case .h264: arguments += ["-profile:v", "high"]
            case .hevc: arguments += ["-profile:v", output10Bit ? "main10" : "main", "-tag:v", "hvc1"]
            }
            // A keyframe about every two seconds keeps the clip seekable in browsers.
            let fps = (fixedRate ?? info.video?.frameRate)?.framesPerSecond ?? 30
            arguments += ["-g", "\(max(1, Int((fps * 2).rounded())))", "-allow_sw", "1"]
        }
        if let audio = info.audio {
            arguments += ["-map", "[aout]", "-c:a", "aac_at", "-b:a", (audio.channels ?? 2) > 2 ? "384k" : "192k"]
        }
        arguments += ["-map_metadata", "0", "-map_chapters", "-1", "-dn", "-sn"]
        if options.container == .mp4 { arguments += ["-movflags", "+faststart"] }
        arguments += ["-progress", "pipe:1", "-nostats", "-f", options.container.muxer, output.path]
        return ExportPlan(arguments: arguments, output: output, duration: edit.duration)
    }

    // MARK: Helpers

    /// Whole microseconds at least `preroll` before `start` (or zero), so arithmetic on it stays exact.
    static func seekPoint(before start: RationalTime) -> RationalTime {
        let micros = Int128(start.value) * 1_000_000 / Int128(start.timescale) - Int128(preroll.value) * 1_000_000 / Int128(preroll.timescale)
        guard micros > 0 else { return .zero }
        return RationalTime(value: Int64(clamping: micros), timescale: 1_000_000)
    }

    /// The scale for a target short side, or a crop to even dimensions; nil when neither applies.
    /// Never upscales: a target at or above the source's short side keeps the source size, and the
    /// expression itself takes the smaller of the target and the input (after autorotation).
    static func scaleFilter(for resolution: ExportResolution, video: MediaInfo.Video) -> String? {
        if let target = resolution.shortSide, video.shortSide.map({ $0 > target }) ?? true {
            return "scale=w='if(gte(iw,ih),-2,min(iw,\(target)))':h='if(gte(iw,ih),min(ih,\(target)),-2)'"
        }
        if let width = video.width, let height = video.height, width % 2 != 0 || height % 2 != 0 {
            return "scale=w='trunc(iw/2)*2':h='trunc(ih/2)*2'"
        }
        return nil
    }

    static func isHighBitDepth(_ pixelFormat: String) -> Bool {
        // Depth digits are part of the component suffix, unlike layout names such as nv12
        // and yuv410p. Packed formats use the total bits per pixel in their names.
        pixelFormat.range(
            of: #"^(?:(?:yuvj?\d{3}p|yuva\d{3}p|gbrap?|gray|ya)(?:9|10|12|14|16)(?:le|be)?|p[024](?:10|12|16)(?:le|be))$"#,
            options: .regularExpression
        ) != nil || [
            "p010", "p012", "p016", "p210", "p212", "p216", "p410", "p412", "p416", "nv20le", "nv20be",
            "rgb48le", "rgb48be", "bgr48le", "bgr48be", "rgba64le", "rgba64be", "bgra64le", "bgra64be",
            "x2rgb10le", "x2rgb10be", "x2bgr10le", "x2bgr10be",
            "y210le", "y210be", "y212le", "y212be", "xv30le", "xv30be", "xv36le", "xv36be",
        ].contains(pixelFormat)
    }

    /// Seconds with up to six decimals, rounded to the nearest microsecond: `1.291667`, `0.5`, `2`.
    static func seconds(_ time: RationalTime) -> String {
        let scaled = Int128(time.value) * 2_000_000 / Int128(time.timescale)
        let micros = (scaled + (scaled >= 0 ? 1 : -1)) / 2
        let negative = micros < 0
        let magnitude = negative ? -micros : micros
        let whole = magnitude / 1_000_000
        var fraction = String(Int64(magnitude % 1_000_000))
        fraction = String(repeating: "0", count: 6 - fraction.count) + fraction
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return (negative ? "-" : "") + "\(Int64(whole))" + (fraction.isEmpty ? "" : ".\(fraction)")
    }

    /// A linear amplitude factor for ffmpeg's `volume` filter; silence is 0.
    static func linear(_ gain: Decibels) -> String {
        String(format: "%.6f", gain.linear)
    }
}

/// The re-encode codecs.
public enum ExportCodec: String, Sendable, Hashable, Codable {
    case h264
    case hevc

    /// The VideoToolbox (hardware) encoder.
    public var encoder: String {
        switch self {
        case .h264: "h264_videotoolbox"
        case .hevc: "hevc_videotoolbox"
        }
    }
}

extension ExportMode {
    /// The re-encode codec, or nil for passthrough.
    public var codec: ExportCodec? {
        switch self {
        case .h264: .h264
        case .hevc: .hevc
        case .passthrough: nil
        }
    }
}
