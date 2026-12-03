import Foundation

/// What an export produces (spec §4.7). H.264 and HEVC re-encode with VideoToolbox;
/// passthrough (smart render) arrives in M5 and is listed so the Export sheet can show it.
public enum ExportMode: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case h264
    case hevc
    case passthrough

    public var id: Self { self }

    public var title: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .passthrough: "Passthrough (smart render)"
        }
    }

    /// Whether this mode can export `info`, and why not when it can't.
    public func availability(for info: MediaInfo) -> ExportAvailability {
        switch self {
        case .h264, .hevc:
            return info.video != nil || info.audio != nil
                ? .available
                : .unavailable("This source has no video or audio to export.")
        case .passthrough:
            guard let video = info.video else {
                return .unavailable("Passthrough needs a video source.")
            }
            guard IngestPlanner.appleVideoCodecs.contains(video.codec) else {
                return .unavailable(
                    "Passthrough needs H.264 or HEVC video. This source is \(ExportMode.displayName(ofCodec: video.codec))."
                )
            }
            return .unavailable("Passthrough (smart render) is available in a later update.")
        }
    }

    /// A codec name for people: `vp9` → `VP9`, `h264` → `H.264`.
    public static func displayName(ofCodec codec: String) -> String {
        switch codec {
        case "h264": "H.264"
        case "hevc": "HEVC"
        case "vp8": "VP8"
        case "vp9": "VP9"
        case "av1": "AV1"
        case "mpeg4": "MPEG-4"
        case "prores": "ProRes"
        default: codec.uppercased()
        }
    }
}

public enum ExportAvailability: Sendable, Hashable {
    case available
    case unavailable(String)

    public var isAvailable: Bool { self == .available }

    public var reason: String? {
        if case let .unavailable(reason) = self { reason } else { nil }
    }
}

/// The output size, named by its short side (`1080p` is 1920×1080 landscape or 1080×1920
/// portrait). Exports never upscale: a target larger than the source keeps the source size.
public enum ExportResolution: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case source
    case p2160
    case p1440
    case p1080
    case p720

    public var id: Self { self }

    /// The short side in pixels; `nil` keeps the source size.
    public var shortSide: Int? {
        switch self {
        case .source: nil
        case .p2160: 2160
        case .p1440: 1440
        case .p1080: 1080
        case .p720: 720
        }
    }

    public var title: String {
        switch self {
        case .source: "Source"
        case .p2160: "2160p (4K)"
        case .p1440: "1440p"
        case .p1080: "1080p"
        case .p720: "720p"
        }
    }

    /// False when the target is larger than a source of known size (it would upscale).
    public func isAvailable(sourceShortSide: Int?) -> Bool {
        guard let shortSide, let sourceShortSide else { return true }
        return shortSide <= sourceShortSide
    }
}

/// VideoToolbox rate control: constant quality (`-q:v`, 1–100) or a target bitrate.
public enum ExportQuality: Sendable, Hashable, Codable {
    case constantQuality(Int)
    /// Kilobits per second.
    case bitrate(kilobits: Int)

    public static let qualityRange = 1...100
    /// The default constant quality: visually close to the source at a moderate size.
    public static let defaultConstantQuality = 65
    public static let bitrateRange = 250...200_000

    public static let `default` = ExportQuality.constantQuality(defaultConstantQuality)

    public var isConstantQuality: Bool {
        if case .constantQuality = self { true } else { false }
    }

    /// A reasonable starting bitrate (kbit/s) for a frame of `shortSide` pixels.
    public static func suggestedBitrate(shortSide: Int?) -> Int {
        guard let shortSide else { return 8000 }
        switch shortSide {
        case 1800...: return 40_000
        case 1300...: return 16_000
        case 900...: return 8000
        case 600...: return 5000
        default: return 2500
        }
    }
}

/// The output frame rate. Exports never raise the frame rate above the source's.
public enum ExportFrameRate: Sendable, Hashable, Codable {
    case source
    case fixed(FrameRate)

    /// The rates offered in the Export sheet.
    public static let standard: [FrameRate] = [
        FrameRate(numerator: 24000, denominator: 1001)!,
        FrameRate(numerator: 24, denominator: 1)!,
        FrameRate(numerator: 25, denominator: 1)!,
        FrameRate(numerator: 30000, denominator: 1001)!,
        FrameRate(numerator: 30, denominator: 1)!,
        FrameRate(numerator: 50, denominator: 1)!,
        FrameRate(numerator: 60000, denominator: 1001)!,
        FrameRate(numerator: 60, denominator: 1)!,
    ]

    public var title: String {
        switch self {
        case .source: "Source"
        case let .fixed(rate): rate.displayString
        }
    }

    /// False when a fixed rate is above the source's (it would duplicate frames).
    public func isAvailable(sourceRate: FrameRate?) -> Bool {
        guard case let .fixed(rate) = self, let sourceRate else { return true }
        return !Self.exceeds(rate, sourceRate)
    }

    /// More than 0.1% faster than `source`.
    static func exceeds(_ rate: FrameRate, _ source: FrameRate) -> Bool {
        rate.framesPerSecond > source.framesPerSecond * 1.001
    }

    /// Within 0.1% of `source`.
    static func matches(_ rate: FrameRate, _ source: FrameRate) -> Bool {
        abs(rate.framesPerSecond / source.framesPerSecond - 1) <= 0.001
    }
}

public enum ExportContainer: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case mp4
    case mov

    public var id: Self { self }

    public var title: String {
        switch self {
        case .mp4: "MP4"
        case .mov: "QuickTime (MOV)"
        }
    }

    public var fileExtension: String { rawValue }

    /// ffmpeg's muxer name.
    var muxer: String { rawValue }
}

/// The Export sheet's choices. The default preset is H.264 at the source resolution and frame
/// rate, constant quality, in an MP4 (spec §12; Passthrough becomes the default in M5).
public struct ExportOptions: Sendable, Hashable, Codable {
    public var mode: ExportMode
    public var resolution: ExportResolution
    public var quality: ExportQuality
    public var frameRate: ExportFrameRate
    public var container: ExportContainer

    public init(
        mode: ExportMode = .h264, resolution: ExportResolution = .source, quality: ExportQuality = .default,
        frameRate: ExportFrameRate = .source, container: ExportContainer = .mp4
    ) {
        self.mode = mode
        self.resolution = resolution
        self.quality = quality
        self.frameRate = frameRate
        self.container = container
    }

    public static let `default` = ExportOptions()

    /// The options with anything `info` can't use replaced by the default: an unavailable mode,
    /// a resolution or frame rate above the source's.
    public func adjusted(for info: MediaInfo) -> ExportOptions {
        var options = self
        if !mode.availability(for: info).isAvailable { options.mode = .h264 }
        if !resolution.isAvailable(sourceShortSide: info.video?.shortSide) { options.resolution = .source }
        if !frameRate.isAvailable(sourceRate: info.video?.frameRate) { options.frameRate = .source }
        return options
    }
}

extension MediaInfo.Video {
    /// The smaller of the coded width and height (unchanged by 90° rotation).
    public var shortSide: Int? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return min(width, height)
    }
}

/// Default export file names and folder (spec §12).
public enum ExportNaming {
    /// `<library>/Exports`.
    public static func exportsFolder(in library: URL) -> URL {
        library.appending(path: "Exports", directoryHint: .isDirectory)
    }

    /// The longest title kept in a suggested name, in UTF-8 bytes.
    static let titleLimit = 200

    /// `<title> (clip).mp4`, with path separators replaced and the title shortened to fit.
    public static func suggestedFileName(title: String, container: ExportContainer) -> String {
        var cleaned = title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { cleaned = "Untitled" }
        while cleaned.utf8.count > titleLimit { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        return "\(cleaned) (clip).\(container.fileExtension)"
    }
}
