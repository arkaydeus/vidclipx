import Foundation
import Testing
import VidClipXCore
@testable import VidClipX

@MainActor
@Suite struct DownloadModelTests {
    let videoURL = URL(string: "https://www.youtube.com/watch?v=abc123XYZ_-")!
    let otherURL = URL(string: "https://vimeo.com/76979871")!

    @Test func rejectsTextThatIsNotAWebAddress() throws {
        let fixture = try Fixture(mode: "success")
        #expect(!fixture.model.submit("not a url"))
        #expect(fixture.model.phase == .idle)
        guard case .error? = fixture.model.sheet else {
            Issue.record("Expected an error sheet")
            return
        }
        fixture.model.dismissSheet()
        #expect(fixture.model.sheet == nil)
    }

    @Test func fetchesMetadataAndDefaultsToTheSettingsQuality() async throws {
        let fixture = try Fixture(mode: "success")
        fixture.settings.defaultQuality = .height(720)
        #expect(fixture.model.submit(" \(videoURL.absoluteString) "))
        #expect(fixture.model.sheet == .download)
        let choice = try await fixture.choice()
        #expect(choice.metadata.title == "Synthetic Test Clip")
        #expect(choice.options.map(\.label) == ["Best · 1080p H.264", "1080p · H.264", "720p · H.264", "Audio only · AAC"])
        #expect(choice.selectedOption?.quality == .height(720))
        let arguments = try fixture.recordedArguments()
        #expect(arguments.contains("-J"))
        #expect(arguments.contains("--ffmpeg-location"))
        #expect(arguments.contains("--no-js-runtimes"))

        fixture.model.cancelChoice()
        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.sheet == nil)
    }

    @Test func completedDownloadAppearsSelectedInTheLibrary() async throws {
        let fixture = try Fixture(mode: "success")
        fixture.model.request(videoURL)
        _ = try await fixture.choice()
        fixture.model.startDownload()
        #expect(fixture.model.activeDownload != nil)
        #expect(fixture.model.sheet == nil)

        try await #require(fixture.eventually { fixture.model.phase == .idle })
        #expect(fixture.library.items.map(\.title) == ["Synthetic Test Clip"])
        #expect(fixture.library.items.first?.duration == 212.5)
        #expect(fixture.library.selectedItem?.mediaURL.lastPathComponent == "Synthetic Test Clip [abc123XYZ_-].mp4")
        #expect(try fixture.recordedArguments().contains("home:" + fixture.libraryFolder.path))
    }

    @Test func failureShowsVerbatimStderrWithUpdateHint() async throws {
        let fixture = try Fixture(mode: "fail")
        fixture.model.request(videoURL)
        _ = try await fixture.choice()
        fixture.model.startDownload()
        try await #require(fixture.eventually { fixture.model.phase == .idle })
        guard case let .error(error)? = fixture.model.sheet else {
            Issue.record("Expected an error sheet")
            return
        }
        #expect(error.details == "ERROR: [youtube] abc123XYZ_-: Unable to extract nsig function code; please report this issue")
        #expect(error.suggestsUpdatingYtDlp)
        #expect(fixture.library.items.isEmpty)
    }

    @Test func cancellingReturnsToIdleAfterRemovingPartialFiles() async throws {
        let fixture = try Fixture(mode: "hang")
        try await fixture.startHangingDownload(videoURL)

        fixture.model.cancelDownload()
        #expect(fixture.model.isCancelling)
        try await #require(fixture.eventually { fixture.model.phase == .idle })
        #expect(fixture.model.sheet == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.libraryFolder.path).isEmpty)
    }

    @Test func secondURLAsksAndWaitingKeepsOneDownloadRunning() async throws {
        let fixture = try Fixture(mode: "hang")
        try await fixture.startHangingDownload(videoURL)

        fixture.model.request(otherURL)
        #expect(fixture.model.conflict?.url == otherURL)
        #expect(fixture.model.conflict?.currentTitle == "Synthetic Test Clip")
        fixture.model.resolveConflict(cancelCurrent: false)
        #expect(fixture.model.conflict == nil)
        #expect(fixture.model.queuedURL == otherURL)
        #expect(fixture.model.activeDownload?.url == videoURL)
        #expect(!fixture.model.isCancelling)

        // Once the running download ends, the waiting URL starts.
        fixture.model.cancelDownload()
        try await #require(fixture.eventually { fixture.model.phase == .fetchingMetadata(otherURL) || fixture.isChoosing(otherURL) })
        #expect(fixture.model.queuedURL == nil)
        fixture.model.cancelChoice()
    }

    @Test func secondURLCanCancelTheCurrentDownload() async throws {
        let fixture = try Fixture(mode: "hang")
        try await fixture.startHangingDownload(videoURL)

        fixture.model.request(otherURL)
        fixture.model.resolveConflict(cancelCurrent: true)
        #expect(fixture.model.isCancelling)
        try await #require(fixture.eventually { fixture.isChoosing(otherURL) })
        #expect(fixture.model.activeDownload == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.libraryFolder.path).isEmpty)
    }

    @Test func missingToolsAreReported() throws {
        let fixture = try Fixture(mode: "success")
        let model = DownloadModel(settings: fixture.settings, library: fixture.library) { nil }
        model.request(videoURL)
        #expect(model.phase == .idle)
        guard case let .error(error)? = model.sheet else {
            Issue.record("Expected an error sheet")
            return
        }
        #expect(error.message.contains("Settings → Tools"))
    }
}

@MainActor
@Suite struct DownloadSettingsModelTests {
    @Test func changesPersistAcrossInstances() throws {
        let suite = "vidclipx-app-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = DownloadSettingsModel(defaults: defaults)
        #expect(first.libraryFolder == DownloadSettings.defaultLibraryFolder)
        #expect(first.libraryFolder.path.hasSuffix("Movies/VidClipX"))
        #expect(first.isDefaultLibraryFolder)
        #expect(first.defaultQuality == .height(1080))

        first.libraryFolder = URL(filePath: "/Volumes/Media/Clips", directoryHint: .isDirectory)
        first.defaultQuality = .audioOnly
        let second = DownloadSettingsModel(defaults: defaults)
        #expect(second.libraryFolder.path == "/Volumes/Media/Clips")
        #expect(second.defaultQuality == .audioOnly)
        #expect(!second.isDefaultLibraryFolder)

        second.useDefaultLibraryFolder()
        #expect(DownloadSettingsModel(defaults: defaults).isDefaultLibraryFolder)
    }
}

/// A DownloadModel wired to a fake yt-dlp shell script and a temporary library.
@MainActor
private final class Fixture {
    let root: URL
    let libraryFolder: URL
    let settings: DownloadSettingsModel
    let library: LibraryModel
    let model: DownloadModel
    private let defaults: UserDefaults
    private let suite = "vidclipx-app-tests-\(UUID().uuidString)"
    private let argumentsFile: URL

    static let json = #"""
    {"id": "abc123XYZ_-", "title": "Synthetic Test Clip", "duration": 212.5,
     "thumbnail": "https://i.example.invalid/t.jpg", "formats": [
      {"format_id": "140", "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2", "tbr": 129},
      {"format_id": "136", "ext": "mp4", "vcodec": "avc1.4d401f", "acodec": "none", "height": 720, "tbr": 1500},
      {"format_id": "137", "ext": "mp4", "vcodec": "avc1.640028", "acodec": "none", "height": 1080, "tbr": 4000}
    ]}
    """#

    static let script = #"""
    #!/bin/sh
    printf '%s\n' "$@" > "$FAKE_ARGS"
    for a in "$@"; do
      if [ "$a" = "-J" ]; then cat "$FAKE_JSON"; exit 0; fi
    done
    home=""; temp=""; prev=""
    for a in "$@"; do
      if [ "$prev" = "--paths" ]; then
        case "$a" in home:*) home="${a#home:}" ;; temp:*) temp="${a#temp:}" ;; esac
      fi
      prev="$a"
    done
    name="Synthetic Test Clip [abc123XYZ_-]"
    case "$FAKE_MODE" in
      success)
        echo "[vidclipx:progress] downloading|50|100|NA|1000|1|NA|NA|avc1|none"
        printf 'media' > "$home/$name.mp4"
        printf '{"id":"abc123XYZ_-","title":"Synthetic Test Clip","duration":212.5}' > "$home/$name.info.json"
        echo "[vidclipx:file] $home/$name.mp4"
        ;;
      fail)
        echo "ERROR: [youtube] abc123XYZ_-: Unable to extract nsig function code; please report this issue" >&2
        exit 1
        ;;
      hang)
        printf '{}' > "$home/$name.info.json"
        printf 'partial' > "$temp/$name.mp4.part"
        echo "[vidclipx:progress] downloading|10|100|NA|1000|30|NA|NA|avc1|none"
        sleep 30 &
        wait
        ;;
    esac
    """#

    init(mode: String) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appending(path: "vidclipx-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        libraryFolder = root.appending(path: "Library", directoryHint: .isDirectory)
        try fm.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
        let executable = root.appending(path: "yt-dlp")
        try Data(Self.script.utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let jsonFile = root.appending(path: "info.json")
        try Data(Self.json.utf8).write(to: jsonFile)
        argumentsFile = root.appending(path: "args.txt")

        defaults = UserDefaults(suiteName: suite)!
        settings = DownloadSettingsModel(defaults: defaults)
        settings.libraryFolder = libraryFolder
        library = LibraryModel(settings: settings)
        let tools = YtDlpTools(
            ytDlp: executable, ffmpegDirectory: root.appending(path: "ffmpeg-location"), deno: root.appending(path: "deno")
        )
        let downloader = Downloader(tools: tools, gracePeriod: .milliseconds(200), environment: [
            "PATH": "/usr/bin:/bin", "FAKE_ARGS": argumentsFile.path, "FAKE_JSON": jsonFile.path, "FAKE_MODE": mode,
        ])
        model = DownloadModel(settings: settings, library: library) { downloader }
    }

    func choice() async throws -> DownloadModel.Choice {
        try await #require(eventually {
            if case .choosing = self.model.phase { true } else { false }
        })
        guard case let .choosing(choice) = model.phase else { throw CancellationError() }
        return choice
    }

    func isChoosing(_ url: URL) -> Bool {
        if case let .choosing(choice) = model.phase { choice.url == url } else { false }
    }

    func startHangingDownload(_ url: URL) async throws {
        model.request(url)
        _ = try await choice()
        model.startDownload()
        try await #require(eventually { self.model.activeDownload?.progress.fraction == 0.1 })
    }

    func recordedArguments() throws -> [String] {
        try String(contentsOf: argumentsFile, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    deinit {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}
