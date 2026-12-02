import Darwin
import Foundation
import Synchronization
import Testing
@testable import VidClipXCore

@Suite struct YtDlpArgumentsTests {
    let tools = YtDlpTools(
        ytDlp: URL(filePath: "/Managed/yt-dlp/2026.11.23/yt-dlp"),
        ffmpegDirectory: URL(filePath: "/Caches/VidClipX/ffmpeg-location/0123456789abcdef"),
        deno: URL(filePath: "/Managed/deno/2.9.8/deno"),
        cacheDirectory: URL(filePath: "/Caches/VidClipX/yt-dlp")
    )
    let url = URL(string: "https://www.youtube.com/watch?v=abc123XYZ_-")!

    /// Spec §3: every invocation pins ffmpeg and the JS runtime to the managed copies.
    @Test func everyInvocationUsesTheManagedFFmpegAndDeno() {
        let invocations = [
            YtDlpArguments.metadata(url: url, tools: tools),
            YtDlpArguments.download(
                url: url, formatSelector: "b", libraryFolder: URL(filePath: "/Lib"),
                tempFolder: URL(filePath: "/Lib/.vidclipx-partial/x"), tools: tools
            ),
        ]
        for arguments in invocations {
            #expect(arguments.adjacent("--ffmpeg-location", "/Caches/VidClipX/ffmpeg-location/0123456789abcdef"))
            #expect(arguments.adjacent("--no-js-runtimes", "--js-runtimes"))
            #expect(arguments.adjacent("--js-runtimes", "deno:/Managed/deno/2.9.8/deno"))
            #expect(arguments.contains("--ignore-config"))
            #expect(arguments.contains("--no-playlist"))
            // The URL comes last, after `--`, so it can never be read as an option.
            #expect(arguments.suffix(2) == ["--", url.absoluteString])
        }
    }

    @Test func metadataUsesDashJ() {
        let arguments = YtDlpArguments.metadata(url: url, tools: tools)
        #expect(arguments.contains("-J"))
    }

    @Test func downloadWritesSidecarsIntoTheLibraryWithProgress() {
        let arguments = YtDlpArguments.download(
            url: url, formatSelector: "bv*+ba/b", libraryFolder: URL(filePath: "/Users/me/Movies/VidClipX"),
            tempFolder: URL(filePath: "/Users/me/Movies/VidClipX/.vidclipx-partial/1"), tools: tools
        )
        #expect(arguments.adjacent("--format", "bv*+ba/b"))
        #expect(arguments.adjacent("--merge-output-format", "mp4/mkv"))
        #expect(arguments.adjacent("--paths", "home:/Users/me/Movies/VidClipX"))
        #expect(arguments.adjacent("--paths", "temp:/Users/me/Movies/VidClipX/.vidclipx-partial/1"))
        #expect(arguments.adjacent("--output", "%(title).200B [%(id)s].%(ext)s"))
        #expect(arguments.adjacent("--convert-thumbnails", "jpg"))
        #expect(arguments.contains("--write-info-json"))
        #expect(arguments.contains("--write-thumbnail"))
        #expect(arguments.contains("--newline"))
        #expect(arguments.adjacent("--progress-template", YtDlpOutput.downloadProgressTemplate))
        #expect(arguments.adjacent("--print", YtDlpOutput.finalPathTemplate))
    }

    @Test func ffmpegLocationLinksBothManagedBinariesIntoOneDirectory() throws {
        let directory = try TemporaryDirectory()
        let ffmpeg = directory.url.appending(path: "tools/ffmpeg/9.1/ffmpeg")
        let ffprobe = directory.url.appending(path: "tools/ffprobe/9.1/ffprobe")
        let root = directory.url.appending(path: "caches/ffmpeg-location")

        let location = try FFmpegLocation.prepare(ffmpeg: ffmpeg, ffprobe: ffprobe, in: root)
        let fm = FileManager.default
        #expect(try fm.destinationOfSymbolicLink(atPath: location.appending(path: "ffmpeg").path) == ffmpeg.path)
        #expect(try fm.destinationOfSymbolicLink(atPath: location.appending(path: "ffprobe").path) == ffprobe.path)
        #expect(try FFmpegLocation.prepare(ffmpeg: ffmpeg, ffprobe: ffprobe, in: root) == location)

        // A broken directory is repaired; a different pin gets its own directory.
        try fm.removeItem(at: location.appending(path: "ffprobe"))
        #expect(try FFmpegLocation.prepare(ffmpeg: ffmpeg, ffprobe: ffprobe, in: root) == location)
        #expect(fm.fileExists(atPath: location.appending(path: "ffprobe").path) == false)  // target itself doesn't exist
        #expect(try fm.destinationOfSymbolicLink(atPath: location.appending(path: "ffprobe").path) == ffprobe.path)
        let other = try FFmpegLocation.prepare(ffmpeg: ffmpeg, ffprobe: directory.url.appending(path: "ffprobe-9.2"), in: root)
        #expect(other != location)
        let leftovers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".staging") }
        #expect(leftovers.isEmpty)
    }

    @Test(arguments: [
        ("https://www.youtube.com/watch?v=abc", "https://www.youtube.com/watch?v=abc"),
        ("  https://vimeo.com/123\n", "https://vimeo.com/123"),
        ("youtube.com/watch?v=abc", "https://youtube.com/watch?v=abc"),
        ("http://example.com/v.mp4", "http://example.com/v.mp4"),
    ])
    func parsesWebURLs(text: String, expected: String) {
        #expect(DownloadURL.parse(text)?.absoluteString == expected)
    }

    @Test(arguments: ["", "hello", "file:///Users/me/a.mp4", "ftp://example.com/a", "https://exa mple.com", "-J"])
    func rejectsNonWebInput(text: String) {
        #expect(DownloadURL.parse(text) == nil)
    }

    @Test func recognisesExtractorBreakage() {
        #expect(YtDlpErrorClassifier.looksLikeExtractorBreakage(
            "ERROR: [youtube] x: Unable to extract nsig function code; please report this issue on https://github.com/yt-dlp/yt-dlp/issues"
        ))
        #expect(YtDlpErrorClassifier.looksLikeExtractorBreakage("ERROR: unable to download video data: HTTP Error 403: Forbidden"))
        #expect(YtDlpErrorClassifier.looksLikeExtractorBreakage("WARNING: [youtube] n challenge solving failed"))
        #expect(!YtDlpErrorClassifier.looksLikeExtractorBreakage("ERROR: [youtube] x: Video unavailable. This video is private"))
        #expect(!YtDlpErrorClassifier.looksLikeExtractorBreakage("ERROR: Unsupported URL: https://example.com/"))
    }
}

@Suite struct DownloaderTests {
    @Test func fetchesMetadataWithManagedTools() async throws {
        let fake = try FakeYtDlp()
        let metadata = try await fake.downloader.fetchMetadata(for: URL(string: "https://www.youtube.com/watch?v=abc123XYZ_-")!)
        #expect(metadata.id == "abc123XYZ_-")
        #expect(metadata.title == "Synthetic Test Clip")
        let arguments = try fake.recordedArguments()
        #expect(arguments.contains("-J"))
        #expect(arguments.adjacent("--ffmpeg-location", fake.tools.ffmpegDirectory.path))
        #expect(arguments.adjacent("--js-runtimes", "deno:" + fake.tools.deno.path))
    }

    @Test func playlistMetadataIsRejected() async throws {
        let fake = try FakeYtDlp(json: #"{"_type": "playlist", "id": "PL", "title": "List", "entries": []}"#)
        await #expect(throws: VideoMetadata.DecodeError.playlist) {
            try await fake.downloader.fetchMetadata(for: URL(string: "https://www.youtube.com/playlist?list=PL")!)
        }
    }

    @Test func downloadsIntoTheLibraryAndReportsProgress() async throws {
        let fake = try FakeYtDlp(mode: "success")
        let updates = Mutex<[DownloadProgress]>([])
        let file = try await fake.downloader.download(fake.request()) { update in
            updates.withLock { $0.append(update) }
        }
        #expect(file == fake.library.appending(path: "Synthetic Test Clip [abc123XYZ_-].mp4"))
        let progress = updates.withLock { $0 }
        #expect(progress.first == .starting)
        #expect(progress.contains { $0.fraction == 0.25 && $0.speed == 524_288.5 && $0.eta == 6 })
        #expect(progress.last?.stage == .processing(postprocessor: "Merger"))

        let names = try FileManager.default.contentsOfDirectory(atPath: fake.library.path).sorted()
        #expect(names == [
            "Synthetic Test Clip [abc123XYZ_-].info.json",
            "Synthetic Test Clip [abc123XYZ_-].jpg",
            "Synthetic Test Clip [abc123XYZ_-].mp4",
        ])
        let arguments = try fake.recordedArguments()
        #expect(arguments.adjacent("--format", FormatSelector.forHeight(1080)))
        #expect(arguments.adjacent("--paths", "home:" + fake.library.path))

        let items = LibraryScanner.scan(fake.library)
        #expect(items.map(\.title) == ["Synthetic Test Clip"])
        #expect(items.first?.duration == 212.5)
        #expect(items.first?.thumbnailURL?.lastPathComponent == "Synthetic Test Clip [abc123XYZ_-].jpg")
    }

    @Test func failureCarriesVerbatimStderrAndCleansUp() async throws {
        let fake = try FakeYtDlp(mode: "fail")
        let error = await #expect(throws: DownloadError.self) {
            try await fake.downloader.download(fake.request())
        }
        guard case let .ytDlpFailed(failure)? = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
        #expect(failure.stderr == """
            [youtube] abc123XYZ_-: Downloading webpage
            ERROR: [youtube] abc123XYZ_-: Unable to extract nsig function code; please report this issue on  \
            https://github.com/yt-dlp/yt-dlp/issues?q= , filling out the appropriate issue template. Confirm you \
            are on the latest version using  yt-dlp -U
            """)
        #expect(failure.exitDescription == "yt-dlp exited with code 1.")
        #expect(failure.looksLikeExtractorBreakage)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fake.library.path).isEmpty)
    }

    @Test func cancellingStopsYtDlpAndRemovesPartialFiles() async throws {
        let fake = try FakeYtDlp(mode: "hang")
        let fm = FileManager.default
        try fm.createDirectory(at: fake.library, withIntermediateDirectories: true)
        // Files that were already in the library must survive.
        let unrelated = fake.library.appending(path: "Other Video [zzz].mp4")
        try Data("keep".utf8).write(to: unrelated)

        let sawProgress = Mutex(false)
        let downloader = fake.downloader
        let request = fake.request()
        let download = Task {
            try await downloader.download(request) { update in
                if update.fraction != nil { sawProgress.withLock { $0 = true } }
            }
        }
        try await #require(eventually { sawProgress.withLock { $0 } })
        let partialRoot = fake.library.appending(path: Downloader.partialFolderName)
        #expect(try fm.contentsOfDirectory(atPath: partialRoot.path).count == 1)
        let pid = try #require(try fake.recordedPID())

        download.cancel()
        let result = await download.result
        #expect(throws: CancellationError.self) { try result.get() }

        // By the time the call returns, yt-dlp has exited and its files are gone.
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(!fm.fileExists(atPath: partialRoot.path))
        #expect(try fm.contentsOfDirectory(atPath: fake.library.path) == ["Other Video [zzz].mp4"])
    }

    @Test func unusableLibraryFolderIsReported() async throws {
        let fake = try FakeYtDlp()
        let file = fake.directory.url.appending(path: "not-a-folder")
        try Data().write(to: file)
        var request = fake.request()
        request.libraryFolder = file
        await #expect(throws: DownloadError.self) {
            try await fake.downloader.download(request)
        }
    }
}

@Suite struct LibraryScannerTests {
    @Test func listsMediaWithSidecarsNewestFirst() throws {
        let directory = try TemporaryDirectory()
        let fm = FileManager.default
        func write(_ name: String, _ contents: String = "x", date: Date? = nil) throws {
            let url = directory.url.appending(path: name)
            try Data(contents.utf8).write(to: url)
            if let date { try fm.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path) }
        }
        try write("Older [old1].mkv", date: Date(timeIntervalSince1970: 1_000))
        try write("Older [old1].info.json", #"{"id":"old1","title":"Older: the real/title","duration":61}"#)
        try write("Older [old1].webp")
        try write("Newer [new2].mp4", date: Date(timeIntervalSince1970: 2_000))
        try write("Newer [new2].jpg")
        try write("Newer [new2].mp4.part")
        try write("notes.txt")
        try write(".hidden.mp4")
        try fm.createDirectory(at: directory.url.appending(path: "Exports/x.mp4"), withIntermediateDirectories: true)

        let items = LibraryScanner.scan(directory.url)
        #expect(items.map(\.title) == ["Newer", "Older: the real/title"])
        #expect(items[0].videoID == "new2")
        #expect(items[0].duration == nil)
        #expect(items[0].thumbnailURL?.lastPathComponent == "Newer [new2].jpg")
        #expect(items[0].infoJSONURL == nil)
        #expect(items[1].duration == 61)
        #expect(items[1].thumbnailURL?.lastPathComponent == "Older [old1].webp")
        #expect(items[1].fileSize == 1)
    }

    @Test func missingFolderIsEmpty() {
        #expect(LibraryScanner.scan(URL(filePath: "/nonexistent/VidClipX")).isEmpty)
    }

    @Test func parsesTitleAndIDFromFileNames() {
        #expect(LibraryScanner.parse(baseName: "A [b] [c]") == ("A [b]", "c"))
        #expect(LibraryScanner.parse(baseName: "Plain") == ("Plain", nil))
    }
}

@Suite struct DownloadSettingsTests {
    @Test func defaultsAndPersistence() throws {
        let suite = "vidclipx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = DownloadSettings.load(from: defaults)
        #expect(initial.defaultQuality == .height(1080))
        #expect(initial.libraryFolder.path.hasSuffix("/Movies/VidClipX"))

        DownloadSettings(libraryFolder: URL(filePath: "/Volumes/Media/Clips"), defaultQuality: .height(720)).save(to: defaults)
        let reloaded = DownloadSettings.load(from: try #require(UserDefaults(suiteName: suite)))
        #expect(reloaded.libraryFolder.path == "/Volumes/Media/Clips")
        #expect(reloaded.defaultQuality == .height(720))

        defaults.set("garbage", forKey: DownloadSettings.defaultQualityKey)
        #expect(DownloadSettings.load(from: defaults).defaultQuality == .height(1080))
    }
}

extension Array where Element == String {
    /// True when `first` is immediately followed by `second` somewhere in the list.
    func adjacent(_ first: String, _ second: String) -> Bool {
        indices.dropLast().contains { self[$0] == first && self[$0 + 1] == second }
    }
}

/// Downloads a real video with the real managed tools (installing them into a temp folder
/// unless they are already in the app's tools folder). Run with
/// `VIDCLIPX_NETWORK_TESTS=1 swift test --filter LiveDownloadNetworkTests`;
/// set `VIDCLIPX_TEST_VIDEO_URL` to try another site.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VIDCLIPX_NETWORK_TESTS"] == "1"))
struct LiveDownloadNetworkTests {
    @Test(.timeLimit(.minutes(10)))
    func downloadsARealVideoAtTheChosenQuality() async throws {
        let environment = ProcessInfo.processInfo.environment
        let url = try #require(DownloadURL.parse(environment["VIDCLIPX_TEST_VIDEO_URL"] ?? "https://www.youtube.com/watch?v=jNQXAC9IVRw"))
        let directory = try TemporaryDirectory()
        let manifest = try ToolManifest.bundled()
        let installed = await ToolManager(manifest: manifest, root: ToolManager.defaultRoot).installedPaths()
        let paths: ToolPaths = if let installed {
            installed
        } else {
            try await ToolManager(manifest: manifest, root: directory.url.appending(path: "tools")).installAll()
        }
        let tools = try YtDlpTools.managed(paths, cachesRoot: directory.url.appending(path: "caches"))
        let downloader = Downloader(tools: tools)

        let metadata = try await downloader.fetchMetadata(for: url)
        let options = QualityPlanner.options(for: metadata)
        #expect(options.count > 1)
        let option = try #require(QualityPlanner.defaultOption(in: options, preferred: .height(360)))

        let library = directory.url.appending(path: "Library")
        let sawProgress = Mutex(false)
        let file = try await downloader.download(DownloadRequest(
            url: url, videoID: metadata.id, formatSelector: option.formatSelector, libraryFolder: library
        )) { update in
            if update.fraction != nil { sawProgress.withLock { $0 = true } }
        }
        #expect(sawProgress.withLock { $0 })
        #expect(file.lastPathComponent.contains("[\(metadata.id)]"))
        let item = try #require(LibraryScanner.scan(library).first)
        #expect(item.mediaURL.lastPathComponent == file.lastPathComponent)
        #expect(item.duration != nil)
        #expect(item.thumbnailURL?.pathExtension == "jpg")
        #expect(!FileManager.default.fileExists(atPath: library.appending(path: Downloader.partialFolderName).path))
        print("Downloaded \(option.label) to \(file.lastPathComponent); library: \(try FileManager.default.contentsOfDirectory(atPath: library.path))")
    }
}
