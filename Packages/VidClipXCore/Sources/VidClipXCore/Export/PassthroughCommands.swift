import Foundation

/// The ffmpeg and ffprobe arguments of a passthrough export (spec §6). Pure, so each step is
/// unit-tested; `ExportEngine` runs them in order inside the export's private work folder.
///
/// 1. Each video segment becomes an MPEG-TS file: re-encoded segments with VideoToolbox matched
///    to the source, copied segments packet for packet. MPEG-TS carries the parameter sets in-band
///    with every keyframe, so each segment brings its own.
/// 2. The audio is copied range by range (whole packets) or encoded once to AAC over the joined
///    timeline with the edit's gains and fades.
/// 3. The concat demuxer joins the segments (`-c copy`) and the result is muxed to MP4 or MOV.
/// 4. ffprobe decodes the result and checks it before it is published.
public enum PassthroughCommands {
    static let header = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
    static let progress = ["-progress", "pipe:1", "-nostats"]

    // MARK: Video

    /// Re-encodes the frames `[firstPTS, limitPTS)` with VideoToolbox, matched to the source.
    ///
    /// The encoder makes no B-frames, so its decode timestamps equal its presentation timestamps;
    /// `dtsShift` (source timebase ticks) moves them back by the copied video's decode delay, so
    /// decode timestamps keep increasing across every join.
    public static func encodeSegment(
        _ segment: SmartRenderSegment, source: ExportSource, encoder: SmartRenderEncoder, dtsShift: Int64, output: URL
    ) -> [String] {
        let (video, timeBase) = videoStream(of: source)
        let start = time(segment.firstPTS, timeBase) - source.containerStart
        let end = time(segment.limitPTS, timeBase) - source.containerStart
        var arguments = header + ["-copyts", "-noautorotate"] + input(source, from: start, to: end)
        var filter = "[0:\(video.streamIndex)]settb=\(timeBase.value)/\(timeBase.timescale),"
            + "trim=start_pts=\(segment.firstPTS):end_pts=\(segment.limitPTS),setpts=PTS-STARTPTS,format=\(encoder.pixelFormat)"
        if let colors = encoder.colorFilter { filter += "," + colors }
        filter += "[v]"
        arguments += ["-filter_complex", filter, "-map", "[v]", "-c:v", encoder.codec.encoder, "-profile:v", encoder.profile]
        if let level = encoder.level { arguments += ["-level", level] }
        arguments += ["-bf", "0", "-q:v", "\(SmartRenderEncoder.quality)", "-allow_sw", "1"]
        arguments += ["-fps_mode", "passthrough", "-enc_time_base:v", "filter"]
        if dtsShift > 0 { arguments += ["-bsf:v", "setts=dts=DTS-\(dtsShift)"] }
        return arguments + ["-an", "-sn", "-dn"] + progress + ["-f", "mpegts", output.path]
    }

    /// Copies the packets presented in `[firstPTS, limitPTS)` (a keyframe to a keyframe).
    /// `limitDTS`, the decode timestamp of the keyframe at `limitPTS`, also stops packets that
    /// follow that keyframe in decode order (an open GOP's leading pictures).
    public static func copySegment(_ segment: SmartRenderSegment, source: ExportSource, limitDTS: Int64?, output: URL) -> [String] {
        let (video, timeBase) = videoStream(of: source)
        let start = time(segment.firstPTS, timeBase) - source.containerStart
        let end = time(segment.limitPTS, timeBase) - source.containerStart
        var drop = "lt(pts*tb\\,\(halfTickBefore(segment.firstPTS, timeBase)))+gte(pts*tb\\,\(halfTickBefore(segment.limitPTS, timeBase)))"
        if let limitDTS { drop += "+gte(dts*tb\\,\(halfTickBefore(limitDTS, timeBase)))" }
        var arguments = header + ["-copyts"]
        arguments += input(source, from: start, to: end)
        arguments += ["-map", "0:\(video.streamIndex)", "-c", "copy", "-bsf:v", "noise=drop='\(drop)'", "-an", "-sn", "-dn"]
        return arguments + progress + ["-f", "mpegts", output.path]
    }

    /// ffprobe arguments that print the first packet (`pts,dts`) at each keyframe in `pts`.
    public static func keyframeTimingProbe(_ pts: [Int64], source: ExportSource) -> [String] {
        let (video, timeBase) = videoStream(of: source)
        // Just past each keyframe, so seeking backwards lands on it.
        let intervals = pts.map { "\(decimal(Int128($0) * 2 + 1, over: 2, timeBase: timeBase))%+#1" }
        return ["-v", "error", "-select_streams", "\(video.streamIndex)", "-read_intervals", intervals.joined(separator: ","),
                "-show_entries", "packet=pts,dts", "-of", "csv=p=0"] + MediaProbe.localInputOptions + ["--", source.url.path]
    }

    /// ffprobe arguments that print the first packet (`pts,dts`) of a copied MPEG-TS segment.
    public static func firstPacketProbe(_ segment: URL) -> [String] {
        ["-v", "error", "-select_streams", "v:0", "-read_intervals", "%+#1", "-show_entries", "packet=pts,dts",
         "-of", "csv=p=0", "-protocol_whitelist", "file", "--", segment.path]
    }

    /// The decode delay of a copied segment (presentation minus decode time of its first packet,
    /// in MPEG-TS's 90 kHz ticks) converted to `timeBase` ticks, rounded up.
    public static func decodeDelay(firstPacket lines: [String], timeBase: RationalTime) -> Int64? {
        guard let (pts, dts) = parseKeyframeTiming(lines).first, pts >= dts else { return nil }
        let numerator = Int128(pts - dts) * Int128(timeBase.timescale)
        let denominator = Int128(90_000) * Int128(timeBase.value)
        return Int64(clamping: (numerator + denominator - 1) / denominator)
    }

    /// Reads `pts,dts` lines into a map from presentation to decode timestamp.
    public static func parseKeyframeTiming(_ lines: [String]) -> [Int64: Int64] {
        var timing: [Int64: Int64] = [:]
        for line in lines {
            let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2, let pts = Int64(fields[0]), let dts = Int64(fields[1]) else { continue }
            timing[pts] = timing[pts] ?? dts
        }
        return timing
    }

    // MARK: Audio

    /// The edit's ranges on the audio's own timeline, with their lengths.
    public static func audioSpans(source: ExportSource, edit: EditModel) -> [(start: RationalTime, duration: RationalTime)] {
        edit.ranges.map { ($0.start + source.timelineOffset + source.containerStart, $0.duration) }
    }

    /// ffprobe arguments listing the audio packets (`pts,duration`) around every range.
    public static func audioPacketProbe(source: ExportSource, edit: EditModel) -> [String]? {
        guard let audio = source.info.audio else { return nil }
        let margin = RationalTime(value: 1, timescale: 1)
        let intervals = audioSpans(source: source, edit: edit).map { span in
            "\(ExportPlanner.seconds(max(.zero, span.start - margin)))%\(ExportPlanner.seconds(span.start + span.duration + margin))"
        }
        return ["-v", "error", "-select_streams", "\(audio.streamIndex)", "-read_intervals", intervals.joined(separator: ","),
                "-show_entries", "packet=pts,duration", "-of", "csv=p=0"] + MediaProbe.localInputOptions + ["--", source.url.path]
    }

    public static func parseAudioPackets(_ lines: [String]) -> [SmartRenderPlanner.AudioPacket] {
        var seen = Set<Int64>()
        return lines.compactMap { line in
            let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2, let pts = Int64(fields[0]), let duration = Int64(fields[1]), duration > 0,
                  seen.insert(pts).inserted else { return nil }
            return SmartRenderPlanner.AudioPacket(pts: pts, duration: duration)
        }.sorted { $0.pts < $1.pts }
    }

    /// Copies one range's audio packets `[firstPTS, endPTS)` into a QuickTime file, which keeps
    /// the stream's own timebase and takes every codec passthrough copies.
    public static func copyAudio(_ run: SmartRenderPlanner.AudioRun, source: ExportSource, timeBase: RationalTime, output: URL) -> [String]? {
        guard let audio = source.info.audio else { return nil }
        let start = time(run.firstPTS, timeBase) - source.containerStart
        let end = time(run.endPTS, timeBase) - source.containerStart
        let drop = "lt(pts*tb\\,\(halfTickBefore(run.firstPTS, timeBase)))+gte(pts*tb\\,\(halfTickBefore(run.endPTS, timeBase)))"
        var arguments = header + ["-copyts"]
        arguments += input(source, from: start, to: end)
        arguments += ["-map", "0:\(audio.streamIndex)", "-c", "copy", "-bsf:a", "noise=drop='\(drop)'", "-vn", "-sn", "-dn"]
        return arguments + progress + ["-f", "mov", output.path]
    }

    /// Encodes the audio once to AAC over the joined timeline, with the gains and fades: the
    /// re-encode export's audio (M4) without its video.
    public static func encodeAudio(source: ExportSource, edit: EditModel, output: URL) throws -> ExportPlan {
        var audioOnly = source
        audioOnly.info.video = nil
        return try ExportPlanner.plan(source: audioOnly, edit: edit, options: ExportOptions(mode: .h264, container: .mp4), output: output)
    }

    // MARK: Joining

    /// An ffconcat list of files in the same folder, each with its exact length.
    public static func concatList(_ entries: [(file: String, duration: RationalTime)]) -> String {
        var lines = ["ffconcat version 1.0"]
        for entry in entries {
            lines.append("file '\(entry.file.replacingOccurrences(of: "'", with: "'\\''"))'")
            lines.append("duration \(ExportPlanner.seconds(entry.duration))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public enum AudioInput: Sendable, Hashable {
        case none
        /// An ffconcat list of copied audio.
        case concat(URL)
        /// An encoded audio file.
        case file(URL)
    }

    /// Joins the video segments (and the audio) without re-encoding into the final container,
    /// with the source's display rotation and global metadata.
    public static func remux(
        videoList: URL, audio: AudioInput, source: ExportSource, codec: ExportCodec, container: ExportContainer,
        rotation: Int? = nil, output: URL
    ) -> [String] {
        var arguments = header
        if let rotation, rotation != 0 { arguments += ["-display_rotation:v:0", "\(rotation)"] }
        arguments += ["-protocol_whitelist", "file", "-f", "concat", "-i", videoList.path]
        var maps = ["-map", "0:v:0"]
        switch audio {
        case .none:
            break
        case let .concat(list):
            arguments += ["-protocol_whitelist", "file", "-f", "concat", "-i", list.path]
            maps += ["-map", "1:a:0"]
        case let .file(url):
            arguments += ["-protocol_whitelist", "file", "-i", url.path]
            maps += ["-map", "1:a:0"]
        }
        let metadataInput = audio == .none ? 1 : 2
        arguments += MediaProbe.localInputOptions + ["-i", source.url.path]
        arguments += maps + ["-map_metadata", "\(metadataInput)", "-map_chapters", "-1", "-c", "copy"]
        arguments += ["-tag:v", codec == .hevc ? "hvc1" : "avc1"]
        if container == .mp4 { arguments += ["-movflags", "+faststart"] }
        return arguments + progress + ["-f", container.muxer, output.path]
    }

    // MARK: Validation

    private static let geometryEntries = "stream_side_data=side_data_type,displaymatrix,rotation"

    /// Probe the original stream, including sources ingested before display transforms were checked.
    static func sourceGeometryProbe(_ source: ExportSource, videoIndex: Int) -> [String] {
        ["-v", "error", "-select_streams", "\(videoIndex)", "-print_format", "json",
         "-show_entries", "stream=width,height:\(geometryEntries)"] + MediaProbe.localInputOptions + ["--", source.url.path]
    }

    static func sourceGeometry(_ probeJSON: String) -> VideoGeometry? {
        guard let source = try? JSONDecoder().decode(ProbedOutput.self, from: Data(probeJSON.utf8)) else { return nil }
        return source.streams?.first?.geometry
    }

    /// ffprobe arguments that decode every frame of the output and report its streams.
    public static func validationProbe(_ output: URL) -> [String] {
        let stream = "stream=index,codec_type,codec_name,codec_tag_string,nb_read_frames,start_time,duration,width,height"
        return ["-v", "error", "-count_frames", "-print_format", "json",
         "-show_entries", "\(stream):\(geometryEntries):format=duration",
         "--", output.path]
    }

    struct VideoGeometry: Sendable, Hashable {
        let width: Int
        let height: Int
        let displayMatrix: [Int32]
        let rotation: Int?

        static let identity: [Int32] = [65_536, 0, 0, 0, 65_536, 0, 0, 0, 1_073_741_824]
    }

    /// What a passthrough output must look like.
    public struct Expectation: Sendable, Hashable {
        public var codec: String
        public var codecTag: String
        /// Exact when the source's frames are indexed; otherwise derived from the duration.
        public var frameCount: Int?
        public var duration: RationalTime
        public var frameDuration: RationalTime
        public var hasAudio: Bool
        /// How far the audio may start or end from the video, in seconds.
        public var audioTolerance: Double
        var geometry: VideoGeometry
    }

    struct ProbedOutput: Decodable {
        struct Stream: Decodable {
            struct SideData: Decodable {
                var side_data_type: String?
                var displaymatrix: String?
                var rotation: Int?
            }

            var codec_type: String?
            var codec_name: String?
            var codec_tag_string: String?
            var nb_read_frames: String?
            var start_time: String?
            var duration: String?
            var width: Int?
            var height: Int?
            var side_data_list: [SideData]?

            var geometry: VideoGeometry? {
                guard let width, let height, width > 0, height > 0 else { return nil }
                guard let display = side_data_list?.first(where: { $0.side_data_type == "Display Matrix" }) else {
                    return VideoGeometry(width: width, height: height, displayMatrix: VideoGeometry.identity, rotation: nil)
                }
                // ffprobe prints the nine fixed-point values in three rows prefixed by offsets.
                let values = display.displaymatrix?.split(separator: "\n").flatMap { row in
                    row.split(separator: ":", maxSplits: 1).dropFirst().flatMap { columns in
                        columns.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
                    }
                }
                guard let values, values.count == 9 else { return nil }
                return VideoGeometry(width: width, height: height, displayMatrix: values, rotation: display.rotation)
            }
        }

        var streams: [Stream]?
    }

    /// The problems ffprobe found in a passthrough output; empty when it is valid. `errors` is
    /// ffprobe's error output while decoding.
    public static func problems(probeJSON: String, errors: [String], expected: Expectation) -> [String] {
        var problems: [String] = []
        let decodeErrors = errors.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let first = decodeErrors.first {
            problems.append("The video doesn’t decode cleanly (\(first)).")
        }
        guard let probed = try? JSONDecoder().decode(ProbedOutput.self, from: Data(probeJSON.utf8)),
              let video = probed.streams?.first(where: { $0.codec_type == "video" }) else {
            return problems + ["The exported file has no readable video."]
        }
        func seconds(_ text: String?) -> Double? { text.flatMap(Double.init) }
        let frame = expected.frameDuration.seconds
        if video.codec_name != expected.codec {
            problems.append("The video is \(video.codec_name ?? "unknown") instead of \(expected.codec).")
        }
        if video.codec_tag_string != expected.codecTag {
            problems.append("The video is tagged \(video.codec_tag_string ?? "unknown") instead of \(expected.codecTag).")
        }
        let geometry = video.geometry
        if geometry?.width != expected.geometry.width || geometry?.height != expected.geometry.height {
            problems.append("The video dimensions differ from the source.")
        }
        if geometry?.displayMatrix != expected.geometry.displayMatrix {
            problems.append("The video display transform differs from the source.")
        }
        let decoded = video.nb_read_frames.flatMap(Int.init)
        if let expectedFrames = expected.frameCount {
            if decoded != expectedFrames {
                problems.append("\(decoded.map(String.init) ?? "No") frames decoded instead of \(expectedFrames).")
            }
        } else if let decoded, frame > 0, abs(Double(decoded) - expected.duration.seconds / frame) > 1 {
            problems.append("\(decoded) frames decoded for \(ExportPlanner.seconds(expected.duration)) s.")
        }
        let videoDuration = seconds(video.duration)
        if let videoDuration {
            if abs(videoDuration - expected.duration.seconds) > frame + 1e-6 {
                problems.append("The video lasts \(videoDuration) s instead of \(ExportPlanner.seconds(expected.duration)) s.")
            }
        } else {
            problems.append("The video has no duration.")
        }
        if expected.hasAudio {
            if let audio = probed.streams?.first(where: { $0.codec_type == "audio" }) {
                let startOffset = abs((seconds(audio.start_time) ?? 0) - (seconds(video.start_time) ?? 0))
                let endOffset = abs((seconds(audio.duration) ?? 0) + (seconds(audio.start_time) ?? 0)
                    - (videoDuration ?? 0) - (seconds(video.start_time) ?? 0))
                if startOffset > expected.audioTolerance + 1e-6 || endOffset > expected.audioTolerance + 1e-6 {
                    problems.append("The audio is out of step with the video.")
                }
            } else {
                problems.append("The exported file has no audio.")
            }
        }
        return problems
    }

    // MARK: Helpers

    static func videoStream(of source: ExportSource) -> (MediaInfo.Video, RationalTime) {
        let video = source.info.video!
        return (video, video.timeBase ?? ExportPlanner.microsecond)
    }

    /// `-ss`/`-t` that read the original from at least a second before `start` to half a second
    /// past `end` (container-relative times), as the re-encode export does.
    static func input(_ source: ExportSource, from start: RationalTime, to end: RationalTime) -> [String] {
        var arguments: [String] = []
        let seek = ExportPlanner.seekPoint(before: start)
        if seek > .zero { arguments += ["-ss", ExportPlanner.seconds(seek)] }
        arguments += ["-t", ExportPlanner.seconds(end - seek + ExportPlanner.postroll)]
        return arguments + MediaProbe.localInputOptions + ["-i", source.url.path]
    }

    static func time(_ ticks: Int64, _ timeBase: RationalTime) -> RationalTime {
        RationalTime(reducing: Int128(ticks) * Int128(timeBase.value), over: Int128(timeBase.timescale))
            ?? RationalTime(seconds: Double(ticks) * timeBase.seconds, timescale: 1_000_000)
    }

    /// Seconds half a timebase tick before `ticks`: a threshold that floating-point packet times
    /// can't land on.
    static func halfTickBefore(_ ticks: Int64, _ timeBase: RationalTime) -> String {
        decimal(Int128(ticks) * 2 - 1, over: 2, timeBase: timeBase)
    }

    /// `numerator / denominator` ticks of `timeBase`, in seconds with nine decimals.
    static func decimal(_ numerator: Int128, over denominator: Int128, timeBase: RationalTime) -> String {
        let top = numerator * Int128(timeBase.value) * 1_000_000_000
        let bottom = denominator * Int128(timeBase.timescale)
        let scaled = (top * 2 + (top >= 0 ? bottom : -bottom)) / (bottom * 2)
        let negative = scaled < 0
        let magnitude = negative ? -scaled : scaled
        var fraction = String(Int64(magnitude % 1_000_000_000))
        fraction = String(repeating: "0", count: 9 - fraction.count) + fraction
        return (negative ? "-" : "") + "\(Int64(magnitude / 1_000_000_000)).\(fraction)"
    }
}
