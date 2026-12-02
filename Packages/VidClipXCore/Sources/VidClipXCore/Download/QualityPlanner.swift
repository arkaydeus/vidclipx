import Foundation

/// A download quality the user can choose or set as their default.
public enum DownloadQuality: Sendable, Hashable, RawRepresentable, Codable {
    /// yt-dlp's own best pick, whatever the codec.
    case best
    /// The best stream at this height (a picker entry), falling back to anything at or below it.
    case height(Int)
    case audioOnly

    public static let defaultQuality = DownloadQuality.height(1080)

    /// The choices offered in Settings as the default download quality.
    public static let settingsChoices: [DownloadQuality] =
        [.best, .height(2160), .height(1440), .height(1080), .height(720), .height(480), .height(360), .audioOnly]

    public init?(rawValue: String) {
        switch rawValue {
        case "best": self = .best
        case "audio": self = .audioOnly
        default:
            guard let height = Int(rawValue), height > 0 else { return nil }
            self = .height(height)
        }
    }

    public var rawValue: String {
        switch self {
        case .best: "best"
        case .audioOnly: "audio"
        case let .height(height): String(height)
        }
    }

    public var displayName: String {
        switch self {
        case .best: "Best"
        case .audioOnly: "Audio only"
        case let .height(height): "\(height)p"
        }
    }
}

/// yt-dlp `-f` format selectors (spec §4.1).
///
/// For a chosen height `H` the preference is H.264 > HEVC > anything else, and m4a/AAC audio
/// over opus. The codec preference is applied first *at exactly* `H` (the picker only offers
/// heights the video actually has), so choosing 2160p on a video whose H.264 stops at 1080p
/// gets 2160p VP9 as labelled, rather than silently dropping to 1080p. Then the spec's
/// `height<=H` chain follows as a fallback in case the formats changed between the metadata
/// fetch and the download.
public enum FormatSelector {
    static let h264 = "[vcodec~='^(avc|h264)']"
    static let hevc = "[vcodec~='^(hvc1|hev1|hevc|h265)']"

    /// `bv*[height=H][vcodec~=h264]+ba[ext=m4a] / … / bv*[height<=H]+ba / b[height<=H] / b`
    public static func forHeight(_ height: Int) -> String {
        let exact = "[height=\(height)]"
        let atMost = "[height<=\(height)]"
        var alternatives: [String] = []
        for scope in [exact, atMost] {
            for codec in [h264, hevc, ""] {
                alternatives.append("bv*\(scope)\(codec)+ba[ext=m4a]")
                alternatives.append("bv*\(scope)\(codec)+ba")
            }
        }
        alternatives.append("b\(atMost)")
        alternatives.append("b")
        return alternatives.joined(separator: "/")
    }

    /// m4a/AAC first, then the best audio (usually opus).
    public static let audioOnly = "ba[ext=m4a]/ba[acodec^=mp4a]/ba"

    /// yt-dlp's default: the best video plus the best audio, or the best combined format.
    public static let best = "bv*+ba/b"

    public static func selector(for quality: DownloadQuality) -> String {
        switch quality {
        case .best: best
        case .audioOnly: audioOnly
        case let .height(height): forHeight(height)
        }
    }
}

/// One entry in the Download sheet's quality picker.
public struct QualityOption: Sendable, Hashable, Identifiable {
    public var quality: DownloadQuality
    /// The video stream VidClipX expects yt-dlp to pick (nil for audio-only).
    public var predictedVideo: VideoFormat?
    public var predictedAudioCodec: AudioCodec?
    public var estimatedSize: Int64?
    public var formatSelector: String

    public var id: String { quality.rawValue }
    public var videoCodec: VideoCodec? { predictedVideo?.videoCodec }
    public var needsPreviewProxy: Bool { videoCodec.map { !$0.isNativelyPreviewable } ?? false }

    /// e.g. "1080p · H.264", "2160p · VP9 (needs preview proxy)", "Audio only · AAC".
    public var label: String {
        let proxy = needsPreviewProxy ? " (needs preview proxy)" : ""
        switch quality {
        case .audioOnly:
            return "Audio only · " + (predictedAudioCodec ?? .unknown).displayName
        case .height:
            let codec = videoCodec?.displayName ?? "Unknown codec"
            return "\(resolutionLabel) · \(codec)\(proxy)"
        case .best:
            guard let videoCodec else { return "Best" }
            let resolution = predictedVideo?.height == nil ? "" : "\(resolutionLabel) "
            return "Best · \(resolution)\(videoCodec.displayName)\(proxy)"
        }
    }

    private var resolutionLabel: String {
        let height = if case let .height(height) = quality { height } else { predictedVideo?.height ?? 0 }
        let fps = predictedVideo?.fps.map { $0 >= 48 ? String(Int($0.rounded())) : "" } ?? ""
        return "\(height)p\(fps)"
    }
}

/// Builds the quality picker from the formats a video actually has.
public enum QualityPlanner {
    /// Best first, then every available height (highest first), then audio-only when the
    /// site offers separate audio.
    public static func options(for metadata: VideoMetadata) -> [QualityOption] {
        let formats = metadata.formats
        let video = formats.filter { $0.hasVideo && $0.height != nil }
        let heights = Set(video.compactMap(\.height)).sorted(by: >)
        var options: [QualityOption] = []

        let bestVideo = video.max { ytDlpRank($0).lexicographicallyPrecedes(ytDlpRank($1)) }
        options.append(option(.best, video: bestVideo, formats: formats))

        for height in heights {
            let candidates = video.filter { $0.height == height }
            let pick = candidates.max { preferenceRank($0).lexicographicallyPrecedes(preferenceRank($1)) }
            options.append(option(.height(height), video: pick, formats: formats))
        }

        if formats.contains(where: \.isAudioOnly) {
            options.append(option(.audioOnly, video: nil, formats: formats))
        }
        return options
    }

    /// The option matching the user's default: the highest available height at or below a
    /// preferred height (or the lowest height if all are higher), Best otherwise.
    public static func defaultOption(in options: [QualityOption], preferred: DownloadQuality) -> QualityOption? {
        let heights = options.compactMap { option -> (Int, QualityOption)? in
            if case let .height(height) = option.quality { (height, option) } else { nil }
        }
        switch preferred {
        case .best:
            return options.first { $0.quality == .best } ?? options.first
        case .audioOnly:
            return options.first { $0.quality == .audioOnly } ?? options.first { $0.quality == .best } ?? options.first
        case let .height(preferredHeight):
            if let match = heights.filter({ $0.0 <= preferredHeight }).max(by: { $0.0 < $1.0 }) { return match.1 }
            if let lowest = heights.min(by: { $0.0 < $1.0 }) { return lowest.1 }
            return options.first { $0.quality == .best } ?? options.first
        }
    }

    // MARK: Prediction

    private static func option(_ quality: DownloadQuality, video: VideoFormat?, formats: [VideoFormat]) -> QualityOption {
        let audio = video?.hasAudio == true ? nil : predictedAudio(in: formats, preferM4A: quality != .best)
        let audioCodec = video?.hasAudio == true ? video?.audioCodec : audio?.audioCodec
        var size: Int64?
        switch (video?.approximateSize, audio?.approximateSize) {
        case let (v?, a?): size = v + a
        case let (v?, nil) where video?.hasAudio == true || audio == nil: size = v
        case let (nil, a?) where quality == .audioOnly: size = a
        default: size = nil
        }
        return QualityOption(
            quality: quality, predictedVideo: video, predictedAudioCodec: audioCodec,
            estimatedSize: size, formatSelector: FormatSelector.selector(for: quality)
        )
    }

    private static func predictedAudio(in formats: [VideoFormat], preferM4A: Bool) -> VideoFormat? {
        let audio = formats.filter(\.isAudioOnly)
        if preferM4A, let m4a = audio.filter({ $0.ext == "m4a" }).max(by: { ($0.tbr ?? 0) < ($1.tbr ?? 0) }) {
            return m4a
        }
        return audio.max { ($0.tbr ?? 0) < ($1.tbr ?? 0) }
    }

    /// Our preference at one height: H.264 > HEVC > others (by yt-dlp's codec order), then fps, then bitrate.
    private static func preferenceRank(_ format: VideoFormat) -> [Double] {
        let codec: Double = switch format.videoCodec {
        case .h264: 3
        case .hevc: 2
        default: 1
        }
        return [codec, ytDlpCodecOrder(format.videoCodec), format.fps ?? 0, format.tbr ?? 0]
    }

    /// Approximates yt-dlp's default sort for "Best": resolution, fps, codec, bitrate.
    private static func ytDlpRank(_ format: VideoFormat) -> [Double] {
        [Double(format.height ?? 0), format.fps ?? 0, ytDlpCodecOrder(format.videoCodec), format.tbr ?? 0]
    }

    private static func ytDlpCodecOrder(_ codec: VideoCodec?) -> Double {
        switch codec {
        case .av1: 6
        case .vp9: 5
        case .hevc: 4
        case .h264: 3
        case .vp8: 2
        case .other: 1
        case .unknown, nil: 0
        }
    }
}
