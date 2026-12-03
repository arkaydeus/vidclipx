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

    public init(url: URL, info: MediaInfo, timelineOffset: RationalTime = .zero) {
        self.url = url
        self.info = info
        self.timelineOffset = timelineOffset
    }

    /// The original behind an opened source, aligned with the preview the edit was made on.
    public init(media: IngestedMedia) {
        var offset = RationalTime.zero
        if let firstPTS = media.keyframes.firstPresentationPTS,
           let firstPreview = media.record.previewTiming?.videoFrameTimes.first {
            let containerStart = media.info.probe.format?.startTime.flatMap { RationalTime(decimalSeconds: $0) } ?? .zero
            offset = media.keyframes.time(ofPTS: firstPTS) - containerStart - firstPreview
        }
        self.init(url: media.source, info: media.info, timelineOffset: offset)
    }
}

public enum ExportError: Error, Sendable, Hashable, CustomStringConvertible {
    case nothingToExport
    case modeUnavailable(String)
    case destinationIsSource
    case cannotCreateFolder(path: String, reason: String)
    case ffmpegFailed(String)
    case missingOutput
    case cannotSave(path: String, reason: String)

    public var description: String {
        switch self {
        case .nothingToExport:
            "There is nothing to export. Add a keep-range (I, then O) first."
        case let .modeUnavailable(reason):
            reason
        case .destinationIsSource:
            "The export can’t replace the file it is reading. Choose another name or folder."
        case let .cannotCreateFolder(path, reason):
            "VidClipX couldn’t create the folder \(path): \(reason)"
        case let .ffmpegFailed(details):
            "ffmpeg couldn’t export the clip." + (details.isEmpty ? "" : "\n\n\(details)")
        case .missingOutput:
            "ffmpeg finished without writing the clip."
        case let .cannotSave(path, reason):
            "VidClipX couldn’t save the clip to \(path): \(reason)"
        }
    }
}

/// The ffmpeg invocation for one export.
public struct ExportPlan: Sendable, Hashable {
    public var arguments: [String]
    /// The file ffmpeg writes (a staging file next to the destination).
    public var output: URL
    /// The joined duration of the kept ranges: the output's expected length.
    public var duration: RationalTime
}

/// Builds the ffmpeg arguments for a re-encode export (spec §4.7, §5). Pure, so every option
/// is unit-tested.
///
/// Each keep-range is its own input, opened with `-ss` a little before the range so ffmpeg
/// seeks instead of decoding the whole source. In `filter_complex`, `trim`/`atrim` cut the range
/// exactly, `setpts`/`asetpts` restart it at zero, `volume` applies the range gain and `afade`
/// the linear edge fades (matching the Edited preview). `concat` joins the ranges in order;
/// then come the master `volume`, `scale`, `fps` and pixel format, and the VideoToolbox encoder.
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

        var arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
        var filters: [String] = []
        var concatInputs = ""
        // Video frames are kept when their timestamp is in [start − ε, end − ε): a quarter frame
        // absorbs timestamp rounding (e.g. WebM's milliseconds) without moving a cut.
        let epsilon = quarter(of: info.video?.frameRate?.frameDuration ?? RationalTime(value: 1, timescale: 120))

        for (index, range) in edit.ranges.enumerated() {
            let start = max(.zero, range.start + source.timelineOffset)
            let end = max(start, range.end + source.timelineOffset)
            let seek = seekPoint(before: start)
            let relativeStart = start - seek
            let relativeEnd = end - seek
            if seek > .zero { arguments += ["-ss", seconds(seek)] }
            arguments += ["-t", seconds(relativeEnd + postroll)]
            arguments += MediaProbe.localInputOptions + ["-i", source.url.path]

            if let video = info.video {
                let trimStart = max(.zero, relativeStart - epsilon)
                let trimEnd = max(.zero, relativeEnd - epsilon)
                filters.append(
                    "[\(index):\(video.streamIndex)]trim=start=\(seconds(trimStart)):end=\(seconds(trimEnd)),setpts=PTS-STARTPTS[v\(index)]"
                )
                concatInputs += "[v\(index)]"
            }
            if let audio = info.audio {
                var chain = [
                    "atrim=start=\(seconds(relativeStart)):end=\(seconds(relativeEnd))",
                    "asetpts=PTS-STARTPTS",
                ]
                if range.gain != .unity { chain.append("volume=\(linear(range.gain))") }
                let duration = end - start
                let fadeIn = edit.effectiveFadeIn(of: range)
                let fadeOut = edit.effectiveFadeOut(of: range)
                if fadeIn > .zero { chain.append("afade=t=in:st=0:d=\(seconds(fadeIn))") }
                if fadeOut > .zero {
                    chain.append("afade=t=out:st=\(seconds(max(.zero, duration - fadeOut))):d=\(seconds(fadeOut))")
                }
                filters.append("[\(index):\(audio.streamIndex)]" + chain.joined(separator: ",") + "[a\(index)]")
                concatInputs += "[a\(index)]"
            }
        }

        let hasVideo = info.video != nil
        let hasAudio = info.audio != nil
        filters.append(
            "\(concatInputs)concat=n=\(edit.ranges.count):v=\(hasVideo ? 1 : 0):a=\(hasAudio ? 1 : 0)"
                + (hasVideo ? "[vc]" : "") + (hasAudio ? "[ac]" : "")
        )

        let output10Bit = codec == .hevc && (info.video?.pixelFormat.map(isHighBitDepth) ?? false)
        var outputRate = info.video?.frameRate
        if let video = info.video {
            var chain: [String] = []
            if let scale = scaleFilter(for: options.resolution, video: video) { chain.append(scale) }
            if case let .fixed(rate) = options.frameRate, video.frameRate.map({ ExportFrameRate.exceeds(rate, $0) || ExportFrameRate.matches(rate, $0) }) != true {
                chain.append("fps=\(rate)")
                outputRate = rate
            }
            chain.append("format=\(output10Bit ? "p010le" : "yuv420p")")
            filters.append("[vc]" + chain.joined(separator: ",") + "[vout]")
        }
        if hasAudio {
            let master = edit.masterGain == .unity ? "anull" : "volume=\(linear(edit.masterGain))"
            filters.append("[ac]\(master)[aout]")
        }

        arguments += ["-filter_complex", filters.joined(separator: ";")]
        if hasVideo {
            arguments += ["-map", "[vout]", "-c:v", codec.encoder]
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
            let fps = outputRate?.framesPerSecond ?? 30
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
        ["10", "12", "16"].contains { pixelFormat.contains($0) }
    }

    static func quarter(of time: RationalTime) -> RationalTime {
        if let scaled = Int32(exactly: Int64(time.timescale) * 4) {
            return RationalTime(value: time.value, timescale: scaled)
        }
        return RationalTime(value: time.value / 4, timescale: time.timescale)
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
