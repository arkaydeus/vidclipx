import Foundation

/// ffprobe's `-show_format -show_streams` JSON, reduced to the fields VidClipX uses.
public struct MediaProbe: Sendable, Hashable, Codable {
    public struct Stream: Sendable, Hashable, Codable {
        public var index: Int
        /// The container track ID, for matching QuickTime streams to AVFoundation tracks.
        public var id: String?
        public var codecType: String?
        public var codecName: String?
        public var codecTagString: String?
        public var profile: String?
        /// The codec level as ffprobe reports it: `level_idc` for H.264 (`40` is 4.0),
        /// 30 × the level for HEVC (`120` is 4.0).
        public var level: Int?
        public var width: Int?
        public var height: Int?
        public var pixelFormat: String?
        public var bitsPerRawSample: String?
        public var rFrameRate: String?
        public var avgFrameRate: String?
        public var timeBase: String?
        public var startPTS: Int64?
        public var durationTS: Int64?
        public var duration: String?
        public var frameCount: String?
        public var sampleRate: String?
        public var channels: Int?
        public var channelLayout: String?
        public var bitRate: String?
        public var colorRange: String?
        public var colorSpace: String?
        public var colorTransfer: String?
        public var colorPrimaries: String?
        public var disposition: Disposition?

        public struct Disposition: Sendable, Hashable, Codable {
            public var isDefault: Int?
            public var attachedPicture: Int?

            enum CodingKeys: String, CodingKey {
                case isDefault = "default"
                case attachedPicture = "attached_pic"
            }
        }

        enum CodingKeys: String, CodingKey {
            case index, id, profile, level, width, height, duration, channels, disposition
            case codecType = "codec_type"
            case codecName = "codec_name"
            case codecTagString = "codec_tag_string"
            case pixelFormat = "pix_fmt"
            case bitsPerRawSample = "bits_per_raw_sample"
            case rFrameRate = "r_frame_rate"
            case avgFrameRate = "avg_frame_rate"
            case timeBase = "time_base"
            case startPTS = "start_pts"
            case durationTS = "duration_ts"
            case frameCount = "nb_frames"
            case sampleRate = "sample_rate"
            case channelLayout = "channel_layout"
            case bitRate = "bit_rate"
            case colorRange = "color_range"
            case colorSpace = "color_space"
            case colorTransfer = "color_transfer"
            case colorPrimaries = "color_primaries"
        }

        public init(
            index: Int, codecType: String? = nil, codecName: String? = nil, codecTagString: String? = nil,
            width: Int? = nil, height: Int? = nil, rFrameRate: String? = nil, avgFrameRate: String? = nil,
            timeBase: String? = nil, sampleRate: String? = nil, channels: Int? = nil,
            disposition: Disposition? = nil
        ) {
            self.index = index
            self.codecType = codecType
            self.codecName = codecName
            self.codecTagString = codecTagString
            self.width = width
            self.height = height
            self.rFrameRate = rFrameRate
            self.avgFrameRate = avgFrameRate
            self.timeBase = timeBase
            self.sampleRate = sampleRate
            self.channels = channels
            self.disposition = disposition
        }

        /// Cover art in MP3/M4A files shows up as a one-frame video stream.
        public var isAttachedPicture: Bool { disposition?.attachedPicture == 1 }
    }

    public struct Format: Sendable, Hashable, Codable {
        public var formatName: String?
        public var duration: String?
        public var size: String?
        public var bitRate: String?
        public var startTime: String?

        enum CodingKeys: String, CodingKey {
            case duration, size
            case formatName = "format_name"
            case bitRate = "bit_rate"
            case startTime = "start_time"
        }

        public init(formatName: String? = nil, duration: String? = nil) {
            self.formatName = formatName
            self.duration = duration
        }
    }

    public var streams: [Stream]
    public var format: Format?

    public init(streams: [Stream], format: Format?) {
        self.streams = streams
        self.format = format
    }

    public static func decode(_ data: Data) throws -> MediaProbe {
        do {
            return try JSONDecoder().decode(MediaProbe.self, from: data)
        } catch {
            throw IngestError.unreadableProbe(String(describing: error))
        }
    }

    /// Input options shared by probing, indexing and conversion. Only standalone media
    /// demuxers are allowed. The MOV demuxer defaults to disabling external data references.
    static let localInputOptions = [
        "-protocol_whitelist", "file",
        "-format_whitelist", "mov,matroska,webm,mp3,wav,aiff,caf,flac,ogg,aac,ac3,eac3,avi,asf,flv,mpegts,mpeg,mpegvideo,mxf,amr,au,ape,wv,tta,dsf",
    ]

    /// `ffprobe` arguments that produce the JSON this type decodes.
    public static func arguments(for source: URL) -> [String] {
        ["-v", "error", "-print_format", "json", "-show_format", "-show_streams"]
            + localInputOptions + ["--", source.path]
    }
}

/// The container families ingest distinguishes (spec §4.3).
public enum ContainerFamily: String, Sendable, Hashable, Codable {
    /// MP4, MOV, M4A, 3GP: ISO base media files AVFoundation reads.
    case quickTime
    /// MKV and WebM.
    case matroska
    /// Audio-only containers AVFoundation reads directly.
    case appleAudio
    case other

    public init(formatName: String?) {
        let names = Set((formatName ?? "").split(separator: ",").map { String($0) })
        if !names.isDisjoint(with: ["mov", "mp4", "m4a", "3gp", "3g2", "mj2"]) {
            self = .quickTime
        } else if !names.isDisjoint(with: ["matroska", "webm"]) {
            self = .matroska
        } else if !names.isDisjoint(with: ["mp3", "wav", "aiff", "caf"]) {
            self = .appleAudio
        } else {
            self = .other
        }
    }
}

/// What ingest learned about a source: its streams, frame rate, duration and container.
public struct MediaInfo: Sendable, Hashable, Codable {
    public struct Video: Sendable, Hashable, Codable {
        public var streamIndex: Int
        public var codec: String
        public var codecTag: String?
        public var profile: String?
        public var width: Int?
        public var height: Int?
        public var pixelFormat: String?
        public var frameRate: FrameRate?
        /// The stream's timebase, e.g. `1/12288`.
        public var timeBase: RationalTime?
    }

    public struct Audio: Sendable, Hashable, Codable {
        public var streamIndex: Int
        public var codec: String
        public var sampleRate: Int?
        public var channels: Int?
        public var channelLayout: String?

        init(stream: MediaProbe.Stream) {
            streamIndex = stream.index
            codec = stream.codecName ?? "unknown"
            sampleRate = stream.sampleRate.flatMap(Int.init)
            channels = stream.channels
            channelLayout = stream.channelLayout
        }
    }

    public var probe: MediaProbe
    public var container: ContainerFamily
    public var video: Video?
    public var audio: Audio?
    /// The container duration, exactly as ffprobe printed it.
    public var duration: RationalTime?

    public init(probe: MediaProbe) {
        self.probe = probe
        container = ContainerFamily(formatName: probe.format?.formatName)
        let videoStream = probe.streams.first { $0.codecType == "video" && !$0.isAttachedPicture && $0.codecName != nil }
        video = videoStream.map { stream in
            Video(
                streamIndex: stream.index, codec: stream.codecName ?? "unknown",
                codecTag: stream.codecTagString, profile: stream.profile,
                width: stream.width, height: stream.height, pixelFormat: stream.pixelFormat,
                frameRate: Self.frameRate(r: stream.rFrameRate, average: stream.avgFrameRate),
                timeBase: stream.timeBase.flatMap(Self.timeBase)
            )
        }
        let audioStream = probe.streams.first { $0.codecType == "audio" && $0.codecName != nil }
        audio = audioStream.map(Audio.init(stream:))
        var duration = probe.format?.duration.flatMap { RationalTime(decimalSeconds: $0) }
        if duration == nil || duration == .zero, let videoStream,
           let ticks = videoStream.durationTS, let base = videoStream.timeBase.flatMap(Self.timeBase) {
            duration = RationalTime(reducing: Int128(ticks) * Int128(base.value), over: Int128(base.timescale))
        }
        self.duration = duration.flatMap { $0 > .zero ? $0 : nil }
    }

    /// The source's frame rate. `r_frame_rate` is the stream's base rate and is exact for
    /// constant-rate video (`30000/1001`); the average is used when the two disagree by
    /// more than 1% (variable frame rate) or `r_frame_rate` is missing.
    static func frameRate(r: String?, average: String?) -> FrameRate? {
        let base = r.flatMap(FrameRate.init)
        let mean = average.flatMap(FrameRate.init)
        switch (base, mean) {
        case let (base?, mean?):
            let ratio = base.framesPerSecond / mean.framesPerSecond
            return abs(ratio - 1) <= 0.01 ? base : mean
        case let (base?, nil):
            return base.framesPerSecond <= 1000 ? base : nil
        case let (nil, mean?):
            return mean
        case (nil, nil):
            return nil
        }
    }

    static func timeBase(_ text: String) -> RationalTime? {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let numerator = Int64(parts[0]), let denominator = Int32(parts[1]),
              numerator > 0, denominator > 0
        else { return nil }
        return RationalTime(value: numerator, timescale: denominator)
    }

    /// The frame grid used for stepping and snapping. Audio-only sources step in 1/30 s.
    public func frameGrid(frameCount: Int64?) -> FrameGrid {
        if let rate = video?.frameRate { return FrameGrid(rate: rate, frameCount: frameCount) }
        return FrameGrid(rate: FrameRate(numerator: 30, denominator: 1)!, frameCount: nil)
    }
}
