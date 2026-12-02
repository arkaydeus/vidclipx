import Foundation
@testable import VidClipXCore

/// A trimmed-down `yt-dlp -J` result shaped like a real YouTube video: H.264 up to 1080p,
/// VP9 and AV1 above, m4a and opus audio, a combined 360p format and a storyboard.
enum Fixtures {
    static let youtubeJSON = #"""
    {
      "id": "abc123XYZ_-",
      "title": "Synthetic Test Clip",
      "duration": 212.5,
      "thumbnail": "https://i.example.invalid/vi/abc123XYZ_-/maxresdefault.webp",
      "webpage_url": "https://www.youtube.com/watch?v=abc123XYZ_-",
      "uploader": "VidClipX",
      "extractor_key": "Youtube",
      "_type": "video",
      "formats": [
        {"format_id": "sb0", "ext": "mhtml", "vcodec": "none", "acodec": "none", "width": 320, "height": 180, "protocol": "mhtml"},
        {"format_id": "249", "ext": "webm", "vcodec": "none", "acodec": "opus", "tbr": 50.1, "filesize": 1300000},
        {"format_id": "251", "ext": "webm", "vcodec": "none", "acodec": "opus", "tbr": 131.2, "filesize": 3400000},
        {"format_id": "140", "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2", "tbr": 129.5, "filesize": 3300000},
        {"format_id": "160", "ext": "mp4", "vcodec": "avc1.4d400c", "acodec": "none", "width": 256, "height": 144, "fps": 30, "tbr": 80},
        {"format_id": "278", "ext": "webm", "vcodec": "vp9", "acodec": "none", "width": 256, "height": 144, "fps": 30, "tbr": 70},
        {"format_id": "18", "ext": "mp4", "vcodec": "avc1.42001E", "acodec": "mp4a.40.2", "width": 640, "height": 360, "fps": 30, "tbr": 500, "filesize_approx": 13000000},
        {"format_id": "134", "ext": "mp4", "vcodec": "avc1.4d401e", "acodec": "none", "width": 640, "height": 360, "fps": 30, "tbr": 400},
        {"format_id": "243", "ext": "webm", "vcodec": "vp9", "acodec": "none", "width": 640, "height": 360, "fps": 30, "tbr": 350},
        {"format_id": "136", "ext": "mp4", "vcodec": "avc1.4d401f", "acodec": "none", "width": 1280, "height": 720, "fps": 30, "tbr": 1500},
        {"format_id": "247", "ext": "webm", "vcodec": "vp9", "acodec": "none", "width": 1280, "height": 720, "fps": 30, "tbr": 1400},
        {"format_id": "398", "ext": "mp4", "vcodec": "av01.0.05M.08", "acodec": "none", "width": 1280, "height": 720, "fps": 30, "tbr": 1100},
        {"format_id": "137", "ext": "mp4", "vcodec": "avc1.640028", "acodec": "none", "width": 1920, "height": 1080, "fps": 30, "tbr": 4000, "filesize": 100000000},
        {"format_id": "248", "ext": "webm", "vcodec": "vp9", "acodec": "none", "width": 1920, "height": 1080, "fps": 30, "tbr": 2600},
        {"format_id": "399", "ext": "mp4", "vcodec": "av01.0.08M.08", "acodec": "none", "width": 1920, "height": 1080, "fps": 30, "tbr": 2100},
        {"format_id": "271", "ext": "webm", "vcodec": "vp9", "acodec": "none", "width": 2560, "height": 1440, "fps": 30, "tbr": 9000},
        {"format_id": "313", "ext": "webm", "vcodec": "vp9", "acodec": "none", "width": 3840, "height": 2160, "fps": 30, "tbr": 18000},
        {"format_id": "401", "ext": "mp4", "vcodec": "av01.0.12M.08", "acodec": "none", "width": 3840, "height": 2160, "fps": 30, "tbr": 15000},
        {"format_id": "broken", "ext": "mp4", "height": "not a number"},
        {"ext": "mp4"}
      ]
    }
    """#

    static var youtube: VideoMetadata { try! VideoMetadata.decode(Data(youtubeJSON.utf8)) }
}

/// A stand-in `yt-dlp` written as a shell script, driven by environment variables.
///
/// - `-J` prints `$FAKE_JSON`.
/// - Downloads behave per `$FAKE_MODE`: `success`, `fail`, or `hang` (writes partial files,
///   prints progress, then waits to be killed).
/// Every invocation records its arguments (one per line) in `$FAKE_ARGS` and its PID in `$FAKE_PID`.
final class FakeYtDlp {
    let directory: TemporaryDirectory
    let executable: URL
    let library: URL
    let argumentsFile: URL
    let pidFile: URL
    let jsonFile: URL

    static let script = #"""
    #!/bin/sh
    printf '%s\n' "$@" > "$FAKE_ARGS"
    echo $$ > "$FAKE_PID"
    for a in "$@"; do
      if [ "$a" = "-J" ]; then cat "$FAKE_JSON"; exit 0; fi
    done
    selector=""; prev=""
    for a in "$@"; do
      if [ "$prev" = "--format" ]; then selector="$a"; fi
      prev="$a"
    done
    name=media
    case "$FAKE_MODE" in
      success)
        echo "[vidclipx:progress] downloading|1048576|4194304|NA|524288.5|6|NA|NA|avc1.640028|none"
        printf 'partial' > "$name.f137.mp4.part"
        echo "WARNING: a harmless warning" >&2
        echo "[vidclipx:progress] finished|4194304|4194304|NA|NA|NA|NA|NA|avc1.640028|none"
        echo "[vidclipx:progress] downloading|10|NA|20|100|NA|NA|NA|none|mp4a.40.2"
        echo "[vidclipx:postprocess] started|Merger" >&2
        echo "[vidclipx:postprocess] started|ThumbnailsConvertor" >&2
        printf '%s' "$selector" > "$name.$FAKE_EXT"
        printf '{"id":"abc123XYZ_-","title":"Synthetic Test Clip","duration":212.5}' > "$name.info.json"
        printf 'jpg' > "$name.jpg"
        echo "[vidclipx:file] $name.$FAKE_EXT"
        ;;
      fail)
        echo "[youtube] abc123XYZ_-: Downloading webpage" >&2
        echo "ERROR: [youtube] abc123XYZ_-: Unable to extract nsig function code; please report this issue on  https://github.com/yt-dlp/yt-dlp/issues?q= , filling out the appropriate issue template. Confirm you are on the latest version using  yt-dlp -U" >&2
        printf '{}' > "$name.info.json"
        exit 1
        ;;
      fail-many)
        printf 'ERROR: Unable to extract first diagnostic\r\n' >&2
        awk 'BEGIN {for (i = 0; i < 5100; ++i) print "diagnostic " i}' >&2
        printf 'last diagnostic' >&2
        exit 1
        ;;
      bad-path)
        ln -s "$FAKE_JSON" "media.mp4"
        echo "[vidclipx:file] media.mp4"
        ;;
      hang)
        printf '{}' > "$name.info.json"
        printf 'partial' > "$name.f137.mp4.part"
        echo "[vidclipx:progress] downloading|1024|4096|NA|100|30|NA|NA|avc1.640028|none"
        sleep 30 &
        wait
        ;;
    esac
    """#

    init(mode: String = "success", json: String = Fixtures.youtubeJSON, ext: String = "mp4") throws {
        directory = try TemporaryDirectory()
        executable = directory.url.appending(path: "yt-dlp")
        library = directory.url.appending(path: "Library", directoryHint: .isDirectory)
        argumentsFile = directory.url.appending(path: "args.txt")
        pidFile = directory.url.appending(path: "pid.txt")
        jsonFile = directory.url.appending(path: "info.json")
        try Data(Self.script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try Data(json.utf8).write(to: jsonFile)
        self.mode = mode
        self.ext = ext
    }

    var mode: String
    let ext: String

    var tools: YtDlpTools {
        YtDlpTools(
            ytDlp: executable,
            ffmpegDirectory: directory.url.appending(path: "ffmpeg-location"),
            deno: directory.url.appending(path: "deno"),
            cacheDirectory: directory.url.appending(path: "cache")
        )
    }

    var downloader: Downloader {
        Downloader(tools: tools, gracePeriod: .milliseconds(200), environment: [
            "PATH": "/usr/bin:/bin",
            "FAKE_ARGS": argumentsFile.path,
            "FAKE_PID": pidFile.path,
            "FAKE_JSON": jsonFile.path,
            "FAKE_MODE": mode,
            "FAKE_EXT": ext,
        ])
    }

    func recordedArguments() throws -> [String] {
        try String(contentsOf: argumentsFile, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            .dropLast().map(String.init)
    }

    func recordedPID() throws -> pid_t? {
        pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func request(selector: String = FormatSelector.forHeight(1080)) -> DownloadRequest {
        DownloadRequest(
            url: URL(string: "https://www.youtube.com/watch?v=abc123XYZ_-")!, videoID: "abc123XYZ_-",
            formatSelector: selector, libraryFolder: library
        )
    }
}
