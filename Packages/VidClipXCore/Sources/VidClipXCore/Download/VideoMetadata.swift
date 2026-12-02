import Foundation

/// The parts of yt-dlp's `-J` info JSON that VidClipX uses.
public struct VideoMetadata: Sendable, Hashable, Decodable {
    public var id: String
    public var title: String
    /// Seconds. yt-dlp reports a float (or nothing for live streams and some sites).
    public var duration: Double?
    public var thumbnail: URL?
    public var webpageURL: URL?
    public var uploader: String?
    public var extractor: String?
    /// The tracks selected by the same Best selector used for downloads.
    public var selectedFormats: [VideoFormat]
    public var formats: [VideoFormat]

    public init(
        id: String, title: String, duration: Double? = nil, thumbnail: URL? = nil,
        webpageURL: URL? = nil, uploader: String? = nil, extractor: String? = nil, formats: [VideoFormat] = [],
        selectedFormats: [VideoFormat] = []
    ) {
        self.id = id
        self.title = title
        self.duration = duration
        self.thumbnail = thumbnail
        self.webpageURL = webpageURL
        self.uploader = uploader
        self.extractor = extractor
        self.formats = formats
        self.selectedFormats = selectedFormats
    }

    enum CodingKeys: String, CodingKey {
        case id, title, duration, thumbnail, uploader, formats, type = "_type"
        case webpageURL = "webpage_url"
        case extractor = "extractor_key"
        case requestedFormats = "requested_formats"
    }

    public enum DecodeError: Error, Sendable, Hashable, CustomStringConvertible {
        case playlist
        case invalidJSON(String)

        public var description: String {
            switch self {
            case .playlist:
                "This URL is a playlist or channel. VidClipX downloads one video at a time; paste the URL of a single video."
            case let .invalidJSON(message):
                "yt-dlp returned metadata VidClipX could not read: \(message)"
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let type = try container.decodeIfPresent(String.self, forKey: .type), type == "playlist" || type == "multi_video" {
            throw DecodeError.playlist
        }
        id = try container.decode(String.self, forKey: .id)
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? id
        duration = try? container.decodeIfPresent(Double.self, forKey: .duration)
        thumbnail = (try? container.decodeIfPresent(String.self, forKey: .thumbnail)).flatMap { URL(string: $0) }
        webpageURL = (try? container.decodeIfPresent(String.self, forKey: .webpageURL)).flatMap { URL(string: $0) }
        uploader = try? container.decodeIfPresent(String.self, forKey: .uploader)
        extractor = try? container.decodeIfPresent(String.self, forKey: .extractor)
        // Skip individual formats that fail to decode rather than rejecting the whole video.
        let lenient = (try? container.decodeIfPresent([Lenient<VideoFormat>].self, forKey: .formats)) ?? []
        formats = lenient.compactMap(\.value)
        let requested = (try? container.decodeIfPresent([Lenient<VideoFormat>].self, forKey: .requestedFormats)) ?? []
        if requested.isEmpty, let single = try? VideoFormat(from: decoder) {
            selectedFormats = [single]
        } else {
            selectedFormats = requested.compactMap(\.value)
        }
    }

    /// Decodes `yt-dlp -J` output.
    public static func decode(_ data: Data) throws -> VideoMetadata {
        do {
            return try JSONDecoder().decode(VideoMetadata.self, from: data)
        } catch let error as DecodeError {
            throw error
        } catch {
            throw DecodeError.invalidJSON(String(describing: error))
        }
    }
}

/// One entry of yt-dlp's `formats` array.
public struct VideoFormat: Sendable, Hashable, Decodable {
    public var formatID: String
    public var ext: String?
    /// `"none"` for audio-only formats; `nil` when the site does not say.
    public var vcodec: String?
    /// `"none"` for video-only formats; `nil` when the site does not say.
    public var acodec: String?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    /// Total bitrate in kbit/s.
    public var tbr: Double?
    public var filesize: Int64?
    public var filesizeApprox: Int64?
    public var formatNote: String?
    public var proto: String?

    public init(
        formatID: String, ext: String? = nil, vcodec: String? = nil, acodec: String? = nil,
        width: Int? = nil, height: Int? = nil, fps: Double? = nil, tbr: Double? = nil,
        filesize: Int64? = nil, filesizeApprox: Int64? = nil, formatNote: String? = nil, proto: String? = nil
    ) {
        self.formatID = formatID
        self.ext = ext
        self.vcodec = vcodec
        self.acodec = acodec
        self.width = width
        self.height = height
        self.fps = fps
        self.tbr = tbr
        self.filesize = filesize
        self.filesizeApprox = filesizeApprox
        self.formatNote = formatNote
        self.proto = proto
    }

    enum CodingKeys: String, CodingKey {
        case ext, vcodec, acodec, width, height, fps, tbr, filesize
        case formatID = "format_id"
        case filesizeApprox = "filesize_approx"
        case formatNote = "format_note"
        case proto = "protocol"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatID = try c.decode(String.self, forKey: .formatID)
        ext = try? c.decodeIfPresent(String.self, forKey: .ext)
        vcodec = try? c.decodeIfPresent(String.self, forKey: .vcodec)
        acodec = try? c.decodeIfPresent(String.self, forKey: .acodec)
        width = (try? c.decodeIfPresent(Double.self, forKey: .width)).flatMap { Int(exactly: $0.rounded()) }
        height = (try? c.decodeIfPresent(Double.self, forKey: .height)).flatMap { Int(exactly: $0.rounded()) }
        fps = try? c.decodeIfPresent(Double.self, forKey: .fps)
        tbr = try? c.decodeIfPresent(Double.self, forKey: .tbr)
        filesize = (try? c.decodeIfPresent(Double.self, forKey: .filesize)).flatMap { Int64(exactly: $0.rounded()) }
        filesizeApprox = (try? c.decodeIfPresent(Double.self, forKey: .filesizeApprox)).flatMap { Int64(exactly: $0.rounded()) }
        formatNote = try? c.decodeIfPresent(String.self, forKey: .formatNote)
        proto = try? c.decodeIfPresent(String.self, forKey: .proto)
    }

    public var hasVideo: Bool { vcodec != "none" && (height != nil || (vcodec != nil && vcodec != "none")) }
    public var hasAudio: Bool { acodec != nil && acodec != "none" }
    public var isAudioOnly: Bool { vcodec == "none" && hasAudio }
    public var isVideoOnly: Bool { hasVideo && acodec == "none" }
    public var videoCodec: VideoCodec? { hasVideo ? VideoCodec(ytDlpCodec: vcodec) : nil }
    public var audioCodec: AudioCodec? { hasAudio ? AudioCodec(ytDlpCodec: acodec, ext: ext) : nil }
    public var approximateSize: Int64? {
        if let filesize, filesize >= 0 { return filesize }
        if let filesizeApprox, filesizeApprox >= 0 { return filesizeApprox }
        return nil
    }
}

/// Decodes `T`, or records `nil` instead of failing the surrounding array.
struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
}

/// Video codec families, as far as preview and export care.
public enum VideoCodec: Sendable, Hashable {
    case h264, hevc, vp9, av1, vp8, other(String), unknown

    public init(ytDlpCodec codec: String?) {
        guard let codec = codec?.lowercased(), !codec.isEmpty, codec != "none" else {
            self = .unknown
            return
        }
        self = if codec.hasPrefix("avc") || codec.hasPrefix("h264") {
            .h264
        } else if codec.hasPrefix("hvc1") || codec.hasPrefix("hev1") || codec.hasPrefix("hevc") || codec.hasPrefix("h265") {
            .hevc
        } else if codec.hasPrefix("vp09") || codec.hasPrefix("vp9") {
            .vp9
        } else if codec.hasPrefix("av01") || codec.hasPrefix("av1") {
            .av1
        } else if codec.hasPrefix("vp8") {
            .vp8
        } else {
            .other(codec.split(separator: ".").first.map(String.init) ?? codec)
        }
    }

    public var displayName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .vp9: "VP9"
        case .av1: "AV1"
        case .vp8: "VP8"
        case let .other(name): name.uppercased()
        case .unknown: "Unknown codec"
        }
    }

    /// AVFoundation previews H.264 and HEVC directly; anything else needs an H.264 proxy (spec §4.3).
    public var isNativelyPreviewable: Bool { self == .h264 || self == .hevc }
}

public enum AudioCodec: Sendable, Hashable {
    case aac, opus, mp3, vorbis, other(String), unknown

    public init(ytDlpCodec codec: String?, ext: String? = nil) {
        let codec = codec?.lowercased() ?? ""
        self = if codec.hasPrefix("mp4a") || codec.hasPrefix("aac") || (codec.isEmpty && ext == "m4a") {
            .aac
        } else if codec.hasPrefix("opus") {
            .opus
        } else if codec.hasPrefix("mp3") {
            .mp3
        } else if codec.hasPrefix("vorbis") {
            .vorbis
        } else if codec.isEmpty || codec == "none" {
            .unknown
        } else {
            .other(codec.split(separator: ".").first.map(String.init) ?? codec)
        }
    }

    public var displayName: String {
        switch self {
        case .aac: "AAC"
        case .opus: "Opus"
        case .mp3: "MP3"
        case .vorbis: "Vorbis"
        case let .other(name): name.uppercased()
        case .unknown: "Unknown codec"
        }
    }
}
