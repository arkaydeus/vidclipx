import Foundation

/// Live status of a running download, parsed from yt-dlp's `--progress-template` output.
public struct DownloadProgress: Sendable, Hashable {
    public enum Stage: Sendable, Hashable {
        case starting
        case downloading(DownloadStream)
        /// A yt-dlp post-processor is running (e.g. merging, converting the thumbnail).
        case processing(postprocessor: String)
    }

    /// Which stream of a format selection is downloading. Video+audio selections download
    /// two streams one after the other, so progress restarts once.
    public enum DownloadStream: Sendable, Hashable {
        case video, audio, combined
    }

    public var stage: Stage
    /// 0...1 for the current stream, or `nil` when the size is unknown.
    public var fraction: Double?
    public var downloadedBytes: Int64?
    public var totalBytes: Int64?
    /// Bytes per second.
    public var speed: Double?
    /// Seconds remaining for the current stream.
    public var eta: Int?

    public init(
        stage: Stage, fraction: Double? = nil, downloadedBytes: Int64? = nil, totalBytes: Int64? = nil,
        speed: Double? = nil, eta: Int? = nil
    ) {
        self.stage = stage
        self.fraction = fraction
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speed = speed
        self.eta = eta
    }

    public static let starting = DownloadProgress(stage: .starting)

    public var stageDescription: String {
        switch stage {
        case .starting: "Starting…"
        case .downloading(.video): "Downloading video"
        case .downloading(.audio): "Downloading audio"
        case .downloading(.combined): "Downloading"
        case let .processing(name): Self.describe(postprocessor: name)
        }
    }

    static func describe(postprocessor name: String) -> String {
        switch name {
        case "Merger": "Merging audio and video…"
        case "ThumbnailsConvertor": "Converting thumbnail…"
        case "MoveFiles": "Finalizing files…"
        case "ExtractAudio": "Extracting audio…"
        case "FixupM3u8", "FixupM4a", "FixupDuplicateMoov", "FixupStretched", "FixupTimestamp", "FixupDuration":
            "Fixing up container…"
        case "VideoRemuxer", "VideoConvertor": "Remuxing…"
        default: "Processing (\(name))…"
        }
    }
}

/// Something yt-dlp reported on stdout or stderr during a download.
public enum YtDlpEvent: Sendable, Hashable {
    case progress(DownloadProgress)
    /// The final path of the downloaded file, after processing in the job directory.
    case finishedFile(String)
}

/// The machine-readable output VidClipX asks yt-dlp for, and its parser.
///
/// Fields are raw numbers (not yt-dlp's formatted `_percent_str`, which can contain colour
/// codes and padding) separated by `|`. Missing fields come through as yt-dlp's `NA`.
public enum YtDlpOutput {
    static let progressMarker = "[vidclipx:progress] "
    static let postprocessMarker = "[vidclipx:postprocess] "
    static let fileMarker = "[vidclipx:file] "

    /// For `--progress-template`.
    public static let downloadProgressTemplate = "download:" + progressMarker + [
        "%(progress.status)s",
        "%(progress.downloaded_bytes)s",
        "%(progress.total_bytes)s",
        "%(progress.total_bytes_estimate)s",
        "%(progress.speed)s",
        "%(progress.eta)s",
        "%(progress.fragment_index)s",
        "%(progress.fragment_count)s",
        "%(info.vcodec)s",
        "%(info.acodec)s",
    ].joined(separator: "|")

    /// For `--progress-template`.
    public static let postprocessProgressTemplate =
        "postprocess:" + postprocessMarker + "%(progress.status)s|%(progress.postprocessor)s"

    /// For `--print`: prints the final path once the staged file is complete.
    public static let finalPathTemplate = "after_move:" + fileMarker + "%(filepath)s"

    /// Parses one output line, or returns `nil` for anything else.
    public static func parse(_ line: String) -> YtDlpEvent? {
        if line.hasPrefix(fileMarker) {
            let path = line.dropFirst(fileMarker.count)
            return path.isEmpty || path == "NA" ? nil : .finishedFile(String(path))
        }
        if line.hasPrefix(postprocessMarker) {
            let fields = line.dropFirst(postprocessMarker.count).split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[0] == "started" || fields[0] == "processing" else { return nil }
            return .progress(DownloadProgress(stage: .processing(postprocessor: String(fields[1]))))
        }
        guard line.hasPrefix(progressMarker) else { return nil }
        let fields = line.dropFirst(progressMarker.count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 10 else { return nil }

        let status = fields[0]
        let downloaded = int64(fields[1])
        let total = int64(fields[2]) ?? int64(fields[3])
        let speed = double(fields[4])
        let eta = double(fields[5]).flatMap { Int(exactly: $0.rounded()) }
        let fragmentIndex = double(fields[6])
        let fragmentCount = double(fields[7])
        let stream: DownloadProgress.DownloadStream = switch (isPresent(codec: fields[8]), isPresent(codec: fields[9])) {
        case (true, false): .video
        case (false, true): .audio
        default: .combined
        }

        var fraction: Double?
        if status == "finished" {
            fraction = 1
        } else if let downloaded, let total, total > 0 {
            fraction = Double(downloaded) / Double(total)
        } else if let fragmentIndex, let fragmentCount, fragmentCount > 0 {
            fraction = fragmentIndex / fragmentCount
        }
        return .progress(DownloadProgress(
            stage: .downloading(stream),
            fraction: fraction.map { min(max($0, 0), 1) },
            downloadedBytes: downloaded,
            totalBytes: total,
            speed: speed,
            eta: status == "finished" ? 0 : eta
        ))
    }

    private static func double(_ field: String) -> Double? {
        guard let value = Double(field), value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func int64(_ field: String) -> Int64? {
        double(field).flatMap { Int64(exactly: $0.rounded()) }
    }

    /// `none` means the stream has no such track; `NA` (unknown) counts as present.
    private static func isPresent(codec: String) -> Bool { codec != "none" }
}
