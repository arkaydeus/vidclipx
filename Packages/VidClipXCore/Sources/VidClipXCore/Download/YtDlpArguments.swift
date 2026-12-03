import Darwin
import Foundation

/// The managed tools yt-dlp is pointed at on every invocation (spec §3).
public struct YtDlpTools: Sendable, Hashable {
    public var ytDlp: URL
    /// A directory holding `ffmpeg` and `ffprobe` (see `FFmpegLocation`).
    public var ffmpegDirectory: URL
    public var deno: URL
    /// yt-dlp's cache (e.g. solved YouTube challenges), kept inside VidClipX's caches.
    public var cacheDirectory: URL?

    public init(ytDlp: URL, ffmpegDirectory: URL, deno: URL, cacheDirectory: URL? = nil) {
        self.ytDlp = ytDlp
        self.ffmpegDirectory = ffmpegDirectory
        self.deno = deno
        self.cacheDirectory = cacheDirectory
    }

    /// `~/Library/Caches/VidClipX`
    public static var defaultCachesRoot: URL {
        URL.cachesDirectory.appending(path: "VidClipX", directoryHint: .isDirectory)
    }

    /// Resolves the managed tool paths, preparing the combined ffmpeg/ffprobe directory.
    public static func managed(_ paths: ToolPaths, cachesRoot: URL = defaultCachesRoot) throws -> YtDlpTools {
        let ffmpegDirectory = try FFmpegLocation.prepare(
            ffmpeg: paths.ffmpeg, ffprobe: paths.ffprobe,
            in: cachesRoot.appending(path: "ffmpeg-location", directoryHint: .isDirectory)
        )
        return YtDlpTools(
            ytDlp: paths.ytDlp, ffmpegDirectory: ffmpegDirectory, deno: paths.deno,
            cacheDirectory: cachesRoot.appending(path: "yt-dlp", directoryHint: .isDirectory)
        )
    }
}

/// Builds yt-dlp argument lists. Every list starts with `common`, so yt-dlp only ever uses
/// the managed ffmpeg, ffprobe and Deno, and never reads a user's yt-dlp config file.
public enum YtDlpArguments {
    /// A fixed name in the job's private working directory. Publication supplies the library name.
    public static let outputTemplate = "media.%(ext)s"
    /// Prefer MP4 when merging separate video and audio streams, MKV when MP4 can't hold them.
    public static let mergeOutputFormat = "mp4/mkv"

    public static func common(_ tools: YtDlpTools) -> [String] {
        var arguments = [
            "--ignore-config",
            "--no-playlist",
            "--color", "never",
            "--ffmpeg-location", tools.ffmpegDirectory.path,
            "--no-js-runtimes",
            "--js-runtimes", "deno:" + tools.deno.path,
        ]
        if let cache = tools.cacheDirectory {
            arguments += ["--cache-dir", cache.path]
        }
        return arguments
    }

    /// `yt-dlp -J`: metadata for one video as JSON on stdout.
    public static func metadata(url: URL, tools: YtDlpTools) -> [String] {
        common(tools) + ["--format", FormatSelector.best, "-J", "--", url.absoluteString]
    }

    /// Downloads all files into the child's private working directory.
    public static func download(
        url: URL, formatSelector: String, extractAudio: Bool = false, tools: YtDlpTools
    ) -> [String] {
        var arguments = common(tools)
        if extractAudio { arguments += ["--extract-audio", "--audio-format", "best"] }
        return arguments + [
            "--format", formatSelector,
            "--merge-output-format", mergeOutputFormat,
            "--output", outputTemplate,
            "--write-info-json",
            "--write-thumbnail",
            "--convert-thumbnails", "jpg",
            "--no-mtime",
            "--newline",
            "--progress",
            "--progress-template", YtDlpOutput.downloadProgressTemplate,
            "--progress-template", YtDlpOutput.postprocessProgressTemplate,
            "--print", YtDlpOutput.finalPathTemplate,
            "--",
            url.absoluteString,
        ]
    }
}

/// yt-dlp's `--ffmpeg-location` takes one directory and looks for both `ffmpeg` and
/// `ffprobe` in it, but the tool manager installs them in separate versioned folders.
/// This creates a small directory of symlinks to the managed copies, named after a hash of
/// their paths so a different pin gets a different directory.
public enum FFmpegLocation {
    public static func prepare(ffmpeg: URL, ffprobe: URL, in root: URL) throws -> URL {
        let fm = FileManager.default
        let key = Checksum.sha256(of: Data("\(ffmpeg.path)\n\(ffprobe.path)".utf8)).prefix(16)
        let directory = root.appending(path: String(key), directoryHint: .isDirectory)
        let links = [("ffmpeg", ffmpeg), ("ffprobe", ffprobe)]

        func isValid() -> Bool {
            links.allSatisfy { name, target in
                (try? fm.destinationOfSymbolicLink(atPath: directory.appending(path: name).path)) == target.path
            }
        }
        if isValid() { return directory }

        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = open(root.appending(path: ".\(key).lock").path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        if isValid() { return directory }
        let staging = root.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        for (name, target) in links {
            try fm.createSymbolicLink(atPath: staging.appending(path: name).path, withDestinationPath: target.path)
        }
        if fm.fileExists(atPath: directory.path) || (try? fm.destinationOfSymbolicLink(atPath: directory.path)) != nil {
            try fm.removeItem(at: directory)
        }
        try fm.moveItem(at: staging, to: directory)
        return directory
    }
}

/// Turns what the user pasted or dropped into a web URL yt-dlp can be given.
public enum DownloadURL {
    public static func parse(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if !trimmed.contains("://") {
            // "youtube.com/watch?v=…" without a scheme.
            guard trimmed.split(separator: "/").first?.contains(".") == true else { return nil }
            trimmed = "https://" + trimmed
        }
        return absoluteWebURL(trimmed)
    }

    static func absoluteWebURL(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host(), !host.isEmpty else { return nil }
        return url
    }
}

/// Recognises yt-dlp failures that usually mean the site changed and yt-dlp needs updating.
public enum YtDlpErrorClassifier {
    static let extractorBreakageSignals = [
        "please report this issue",
        "confirm you are on the latest version",
        "unable to extract",
        "nsig extraction failed",
        "signature extraction failed",
        "challenge solving failed",
        "n challenge",
        "unable to download api page",
        "failed to parse json",
        "no video formats found",
        "requested format is not available",
        "http error 403",
    ]

    public static func looksLikeExtractorBreakage(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return extractorBreakageSignals.contains { text.contains($0) }
    }
}
