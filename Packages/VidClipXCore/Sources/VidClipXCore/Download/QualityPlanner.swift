import Foundation

/// A download quality the user can choose or set as their default.
public enum DownloadQuality: Sendable, Hashable, RawRepresentable, Codable {
    /// yt-dlp's own best pick, whatever the codec.
    case best
    /// A video height ceiling (a picker entry).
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

/// yt-dlp format selectors. Each codec tier applies to all video at or below the cap.
public enum FormatSelector {
    static let codecTiers: [(VideoCodec?, String)] = [
        (.h264, "[vcodec~='(?i)^(avc|h264)']"),
        (.hevc, "[vcodec~='(?i)^(hvc1|hev1|hevc|h265)']"),
        (nil, ""),
    ]
    static let aac = "[acodec~='(?i)^(mp4a|aac)']"
    static let separateAudio = ["ba[ext=m4a]", "ba" + aac, "ba"]

    public static func forHeight(_ height: Int) -> String {
        let cap = "[height<=\(height)]"
        let videoWithAudio = codecTiers.flatMap { _, codec in
            ["bv*\(cap)\(codec)+(\(audioOnly))", "b\(cap)\(codec)"]
        }
        let silentVideo = codecTiers.map { _, codec in "bv\(cap)\(codec)" }
        return (videoWithAudio + silentVideo).joined(separator: "/")
    }

    /// Prefer m4a, then AAC in other containers, then the best separate audio.
    public static let audioOnly = separateAudio.joined(separator: "/")
    static let combinedAudio = "b\(aac)/b"

    /// yt-dlp's best video plus audio, or the best combined format.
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
    public var extractAudio = false

    public var id: String { quality.rawValue }
    public var videoCodec: VideoCodec? { predictedVideo?.videoCodec }
    public var needsPreviewProxy: Bool { videoCodec.map { !$0.isNativelyPreviewable } ?? false }

    /// e.g. "1080p · H.264", "2160p · VP9 (needs preview proxy)", "Audio only · AAC".
    public var label: String {
        let proxy = needsPreviewProxy ? " (needs preview proxy)" : ""
        switch quality {
        case .audioOnly:
            return predictedAudioCodec.map { "Audio only · " + $0.displayName } ?? "Audio only"
        case .height:
            let codec = videoCodec?.displayName ?? "Unknown codec"
            let cap = if case let .height(height) = quality, predictedVideo?.height != height {
                "\(height)p max · "
            } else { "" }
            return "\(cap)\(resolutionLabel) · \(codec)\(proxy)"
        case .best:
            guard let videoCodec else { return "Best" }
            let resolution = predictedVideo?.height == nil ? "" : "\(resolutionLabel) "
            return "Best · \(resolution)\(videoCodec.displayName)\(proxy)"
        }
    }

    private var resolutionLabel: String {
        let height = predictedVideo?.height ?? 0
        let fps = predictedVideo?.fps.flatMap { $0 >= 48 ? Int(exactly: $0.rounded()) : nil }
            .map(String.init) ?? ""
        return "\(height)p\(fps)"
    }
}

/// Builds the quality picker from the formats a video actually has.
public enum QualityPlanner {
    /// Best first, followed by height ceilings and an audio option when audio is available.
    /// yt-dlp supplies formats sorted worst to best, so each tier takes its last match.
    public static func options(for metadata: VideoMetadata) -> [QualityOption] {
        let video = metadata.formats.filter(\.hasVideo)
        let separateAudio = metadata.formats.filter(\.isAudioOnly)
        let preferredAudio = separateAudio.last { $0.ext == "m4a" }
            ?? separateAudio.last { $0.audioCodec == .aac }
            ?? separateAudio.last
        let selected = metadata.selectedFormats
        let bestAudio = selected.last(where: \.hasAudio) ?? separateAudio.last
        let bestVideo = if selected.isEmpty {
            separateAudio.isEmpty ? video.last(where: \.hasAudio) : video.last
        } else {
            selected.last(where: \.hasVideo)
        }
        var options = [option(.best, video: bestVideo, audio: bestAudio, selector: FormatSelector.best)]

        for height in Set(video.compactMap(\.height).filter { $0 > 0 }).sorted(by: >) {
            let candidates = video.filter { ($0.height ?? .max) <= height }
            let tiers = FormatSelector.codecTiers.map { codec, _ in
                candidates.filter { codec == nil || $0.videoCodec == codec }
            }
            let withAudio = tiers.lazy.compactMap { tier in
                preferredAudio == nil ? tier.last(where: \.hasAudio) : tier.last
            }.first
            let pick = withAudio ?? tiers.lazy.compactMap { $0.last(where: \.isVideoOnly) }.first
            guard let pick else { continue }
            options.append(option(.height(height), video: pick, audio: preferredAudio, selector: FormatSelector.forHeight(height)))
        }

        if let audio = preferredAudio {
            options.append(option(.audioOnly, video: nil, audio: audio, selector: FormatSelector.audioOnly))
        } else if let combined = video.last(where: { $0.audioCodec == .aac }) ?? video.last(where: \.hasAudio) {
            var extracted = option(.audioOnly, video: nil, audio: combined, selector: FormatSelector.combinedAudio)
            extracted.extractAudio = true
            extracted.estimatedSize = nil
            // The best-audio extractor keeps these codecs. Other inputs can require conversion.
            switch combined.audioCodec {
            case .aac, .opus, .mp3, .vorbis: break
            default: extracted.predictedAudioCodec = nil
            }
            options.append(extracted)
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

    private static func option(
        _ quality: DownloadQuality, video: VideoFormat?, audio: VideoFormat?, selector: String
    ) -> QualityOption {
        let separateAudio = video?.hasAudio == true ? nil : audio
        let audioCodec = video?.audioCodec ?? separateAudio?.audioCodec
        var size: Int64?
        switch (video?.approximateSize, separateAudio?.approximateSize) {
        case let (v?, a?):
            let sum = v.addingReportingOverflow(a)
            size = sum.overflow ? nil : sum.partialValue
        case let (v?, nil) where separateAudio == nil: size = v
        case let (nil, a?) where video == nil: size = a
        default: size = nil
        }
        return QualityOption(
            quality: quality, predictedVideo: video, predictedAudioCodec: audioCodec,
            estimatedSize: size, formatSelector: selector
        )
    }
}
