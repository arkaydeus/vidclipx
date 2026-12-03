import Foundation

/// How a source becomes something AVFoundation can preview (spec §4.3). The original is
/// never modified, and export always reads the original.
public struct IngestPlan: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        /// AVFoundation plays the original as it is.
        case direct
        /// The video is copied losslessly into an MP4 in the cache.
        case remux
        /// The video is re-encoded to an H.264 preview proxy with VideoToolbox.
        case proxy
    }

    public enum VideoAction: Sendable, Hashable, Codable {
        /// Stream copy. HEVC is retagged `hvc1`, which Apple players require.
        case copy(retagHVC1: Bool)
        /// `h264_videotoolbox`, scaled to fit `maxDimension`.
        case encodeH264
    }

    public enum AudioAction: String, Sendable, Hashable, Codable {
        case copy
        /// Codecs AVFoundation can't play in MP4 (Opus, Vorbis, FLAC, …) are encoded to AAC.
        case encodeAAC
    }

    public var kind: Kind
    public var video: VideoAction?
    public var audio: AudioAction?

    public init(kind: Kind, video: VideoAction? = nil, audio: AudioAction? = nil) {
        self.kind = kind
        self.video = video
        self.audio = audio
    }

    public static let direct = IngestPlan(kind: .direct)

    /// A short description for the inspector, e.g. "Remuxed to MP4".
    public var displayName: String {
        switch kind {
        case .direct: "Original file"
        case .remux: video == nil ? "Remuxed to MP4 (audio copied)" : "Remuxed to MP4 (video copied)"
        case .proxy: video == nil ? "Audio preview (AAC)" : "H.264 preview proxy"
        }
    }
}

/// Decides the ingest plan from ffprobe's description of a source.
public enum IngestPlanner {
    /// Video codecs Apple's players decode.
    public static let appleVideoCodecs: Set<String> = ["h264", "hevc"]
    /// Audio codecs Apple's players decode from an MP4.
    public static let appleAudioCodecs: Set<String> = ["aac", "alac", "mp3", "ac3", "eac3"]

    public static func plan(for info: MediaInfo) throws -> IngestPlan {
        guard info.video != nil || info.audio != nil else { throw IngestError.noPlayableStreams }
        switch info.container {
        case .quickTime where info.video.map({ appleVideoCodecs.contains($0.codec) }) ?? true:
            return .direct
        case .appleAudio where info.video == nil:
            return .direct
        default:
            return fallback(for: info)
        }
    }

    /// Used when AVFoundation turns down a direct candidate or the container needs converting.
    public static func fallback(for info: MediaInfo) -> IngestPlan {
        let audio: IngestPlan.AudioAction? = info.audio.map { appleAudioCodecs.contains($0.codec) ? .copy : .encodeAAC }
        guard let video = info.video else {
            return IngestPlan(kind: audio == .copy ? .remux : .proxy, audio: audio)
        }
        if appleVideoCodecs.contains(video.codec) {
            return IngestPlan(kind: .remux, video: .copy(retagHVC1: video.codec == "hevc"), audio: audio)
        }
        return IngestPlan(kind: .proxy, video: .encodeH264, audio: audio)
    }

    /// The longest side of a preview proxy. Larger sources are scaled down; smaller ones keep their size.
    public static let proxyMaxDimension = 1920

    /// Even output dimensions no larger than `maxDimension`, or `nil` when no scaling is needed.
    public static func proxySize(width: Int?, height: Int?, maxDimension: Int = proxyMaxDimension) -> (width: Int, height: Int)? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        let longest = max(width, height)
        guard longest > maxDimension || width % 2 != 0 || height % 2 != 0 else { return nil }
        let scale = min(1, Double(maxDimension) / Double(longest))
        func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        return (even(Double(width) * scale), even(Double(height) * scale))
    }

    /// The ffmpeg arguments that turn `source` into the preview at `output` (an MP4).
    public static func ffmpegArguments(
        plan: IngestPlan, info: MediaInfo, source: URL, output: URL
    ) -> [String] {
        var arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
            + MediaProbe.localInputOptions + ["-i", source.path]
        if let video = info.video, let action = plan.video {
            arguments += ["-map", "0:\(video.streamIndex)"]
            switch action {
            case let .copy(retagHVC1):
                arguments += ["-c:v", "copy"]
                if retagHVC1 { arguments += ["-tag:v", "hvc1"] }
            case .encodeH264:
                // Keep every source timestamp, so the proxy has the source's frame grid.
                arguments += ["-fps_mode", "passthrough", "-enc_time_base:v", "demux"]
                if let size = proxySize(width: video.width, height: video.height) {
                    arguments += ["-vf", "scale=\(size.width):\(size.height)"]
                }
                let fps = video.frameRate?.framesPerSecond ?? 30
                // A keyframe about every half second keeps scrubbing responsive.
                let gop = max(1, Int((fps / 2).rounded(.up)))
                arguments += [
                    "-c:v", "h264_videotoolbox", "-q:v", "65", "-allow_sw", "1",
                    "-profile:v", "high", "-pix_fmt", "yuv420p", "-g", "\(gop)",
                ]
            }
        }
        if let audio = info.audio, let action = plan.audio {
            arguments += ["-map", "0:\(audio.streamIndex)"]
            switch action {
            case .copy:
                arguments += ["-c:a", "copy"]
            case .encodeAAC:
                arguments += ["-c:a", "aac_at", "-b:a", "192k"]
            }
        }
        arguments += ["-dn", "-sn", "-progress", "pipe:1", "-nostats", "-f", "mp4", output.path]
        return arguments
    }
}

/// Reads ffmpeg's `-progress pipe:1` key=value lines.
public struct FFmpegProgress: Sendable, Hashable {
    /// How far ffmpeg has written, in microseconds of output.
    public private(set) var outTimeMicroseconds: Int64?
    /// Encoding speed as a multiple of real time (`speed=2.5x`), when ffmpeg knows it.
    public private(set) var speed: Double?
    public private(set) var isFinished = false

    public init() {}

    /// Returns true when the line changed the progress.
    @discardableResult
    public mutating func feed(_ line: String) -> Bool {
        guard let equals = line.firstIndex(of: "=") else { return false }
        let key = line[..<equals]
        let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        switch key {
        case "out_time_us", "out_time_ms":
            // Despite its name, ffmpeg's out_time_ms is also in microseconds.
            guard let microseconds = Int64(value), microseconds >= 0 else { return false }
            outTimeMicroseconds = microseconds
            return true
        case "speed":
            guard value.hasSuffix("x"), let speed = Double(value.dropLast()), speed.isFinite, speed > 0 else { return false }
            self.speed = speed
            return true
        case "progress":
            if value == "end" {
                isFinished = true
                return true
            }
            return false
        default:
            return false
        }
    }

    /// 0…1 of `duration`, or `nil` before ffmpeg reports a time.
    public func fraction(of duration: RationalTime?) -> Double? {
        if isFinished { return 1 }
        guard let outTimeMicroseconds, let duration, duration > .zero else { return nil }
        return min(1, max(0, Double(outTimeMicroseconds) / 1_000_000 / duration.seconds))
    }
}
