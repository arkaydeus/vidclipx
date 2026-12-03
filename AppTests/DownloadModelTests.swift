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

    @Test func completedDownloadAppearsSelectedInTheLibraryAndOpensInTheEditor() async throws {
        let fixture = try Fixture(mode: "success")
        let editor = try EditorFixture()
        fixture.model.openFinishedDownloads(in: editor.model)
        fixture.model.request(videoURL)
        _ = try await fixture.choice()
        fixture.model.startDownload()
        #expect(fixture.model.activeDownload != nil)
        #expect(fixture.model.sheet == nil)

        try await #require(fixture.eventually { fixture.model.phase == .idle })
        #expect(fixture.library.items.map(\.title) == ["Synthetic Test Clip"])
        #expect(fixture.library.items.first?.duration == 212.5)
        #expect(fixture.library.selectedItem?.mediaURL.lastPathComponent == "Synthetic Test Clip [abc123XYZ_-].mp4")
        #expect(!((try fixture.recordedArguments()).contains("--paths")))
        try await #require(editor.eventually { editor.model.isReady })
        #expect(editor.model.media?.source.path == fixture.library.selectedItem?.mediaURL.resolvingSymlinksInPath().path)
    }

    @Test(arguments: [false, true])
    func completedDownloadPreservesUndoAndRedoHistory(hasRange: Bool) async throws {
        let fixture = try Fixture(mode: "success")
        let editor = try EditorFixture()
        let existing = fixture.libraryFolder.appending(path: "Original.mp4")
        try Data("existing download".utf8).write(to: existing)
        await fixture.library.refresh()
        fixture.library.select(fileNamed: existing.lastPathComponent)
        let selection = try #require(fixture.library.selection)
        fixture.library.openSelection(selection, in: editor.model)
        try await #require(editor.eventually { editor.model.isReady })
        if hasRange {
            editor.model.seek(toEditedFrame: 3)
            editor.model.splitAtPlayhead()
        }
        editor.model.setMasterGain(Decibels(9))
        editor.model.undoManager.undo()
        let edit = editor.model.edit
        fixture.model.openFinishedDownloads(in: editor.model)

        fixture.model.request(videoURL)
        _ = try await fixture.choice()
        fixture.model.startDownload()
        try await #require(fixture.eventually { fixture.model.phase == .idle })

        #expect(fixture.library.items.count == 2)
        #expect(fixture.library.selection == selection)
        #expect(editor.model.sourceURL?.lastPathComponent == existing.lastPathComponent)
        #expect(editor.model.edit == edit)
        #expect(editor.model.undoManager.canUndo == hasRange)
        #expect(editor.model.undoManager.canRedo)
        editor.model.undoManager.redo()
        #expect(editor.model.edit.masterGain == Decibels(9))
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
        #expect(error.details == "ERROR: [youtube] abc123XYZ_-: Unable to extract nsig function code; please report this issue\n")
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

    @Test(.timeLimit(.minutes(1)))
    func successfulRefreshKeepsJobAndQueueOwnershipUntilItFinishes() async throws {
        let refresh = TestGate()
        let waitingFetch = TestGate()
        let waitingURL = otherURL
        let fixture = try Fixture(mode: "success", scan: { folder in
            await refresh.pause()
            return LibraryScanner.scan(folder)
        }, fetch: { downloader, url in
            if url == waitingURL { await waitingFetch.pause() }
            return try await downloader.fetchMetadata(for: url)
        })
        let third = try #require(URL(string: "https://example.invalid/third"))
        fixture.model.request(videoURL)
        _ = try await fixture.choice()
        fixture.model.startDownload()
        fixture.model.request(otherURL)
        fixture.model.resolveConflict(cancelCurrent: false)
        await refresh.waitUntilPaused()

        #expect(fixture.model.activeDownload?.url == videoURL)
        #expect(fixture.model.queuedURL == otherURL)
        fixture.model.request(third)
        #expect(fixture.model.conflict?.url == third)
        #expect(fixture.model.queuedURL == otherURL)
        await refresh.release()

        await waitingFetch.waitUntilPaused()
        #expect(fixture.model.phase == .fetchingMetadata(otherURL))
        #expect(fixture.library.selectedItem != nil)
        #expect(fixture.model.activeDownload == nil)
        #expect(fixture.model.queuedURL == nil)
        fixture.model.resolveConflict(cancelCurrent: false)
        #expect(fixture.model.phase == .fetchingMetadata(third))
        await waitingFetch.release()
        try await #require(fixture.eventually { fixture.isChoosing(third) })
    }

    @Test(.timeLimit(.minutes(1)))
    func quittingDuringFinalRefreshSuppressesSelectionAndAutoOpen() async throws {
        let refresh = TestGate()
        let fixture = try Fixture(mode: "success", scan: { folder in
            await refresh.pause()
            return LibraryScanner.scan(folder)
        })
        let editor = EditorModel(makeIngest: { nil })
        fixture.model.openFinishedDownloads(in: editor)
        fixture.model.request(videoURL)
        _ = try await fixture.choice()
        fixture.model.startDownload()
        await refresh.waitUntilPaused()
        fixture.model.beginTermination()
        await refresh.release()
        await fixture.model.finishForTermination()
        #expect(fixture.model.phase == .idle)
        #expect(fixture.library.selectedItem == nil)
        #expect(editor.state == .empty)
    }

    @Test(.timeLimit(.minutes(1)))
    func rapidReplacementRejectsSupersededResultsForSameAndDifferentURLs() async throws {
        let fixture = try Fixture(mode: "success")
        let old = TestGate()
        let calls = FetchCalls()
        let model = DownloadModel(settings: fixture.settings, library: fixture.library, fetch: { _, url in
            let number = await calls.record()
            if number == 1 { await old.pause() }
            return VideoMetadata(id: "test", title: "\(number) \(url.absoluteString)")
        }) { fixture.downloader }

        model.request(videoURL)
        await old.waitUntilPaused()
        model.request(otherURL)
        model.request(videoURL)
        #expect(model.phase == .fetchingMetadata(videoURL))
        await old.release()
        try await #require(fixture.eventually {
            if case let .choosing(choice) = model.phase { return choice.metadata.title.hasPrefix("2 ") }
            return false
        })
        model.request(otherURL)
        try await #require(fixture.eventually {
            if case let .choosing(choice) = model.phase { return choice.url == otherURL }
            return false
        })
    }

    @Test func queuedMetadataFailureCannotReplaceDownloadFailure() async throws {
        let fixture = try Fixture(mode: "fail")
        let videoURL = videoURL
        let model = DownloadModel(settings: fixture.settings, library: fixture.library, fetch: { downloader, url in
            if url != videoURL { throw DownloadError.outputNotFound }
            return try await downloader.fetchMetadata(for: url)
        }) { fixture.downloader }
        model.request(videoURL)
        try await #require(fixture.eventually { if case .choosing = model.phase { true } else { false } })
        model.startDownload()
        model.request(otherURL)
        model.resolveConflict(cancelCurrent: false)
        try await #require(fixture.eventually { model.phase == .idle && model.error != nil })
        #expect(model.error?.title == "Download failed")
        #expect(model.error?.details?.contains("Unable to extract") == true)
        model.dismissSheet()
        #expect(model.error?.title == "Couldn’t get video info")
    }

    @Test func missingToolsAtDownloadTimeKeepTheChoiceAndShowAnError() async throws {
        let fixture = try Fixture(mode: "success")
        let readiness = ToolReadiness()
        let model = DownloadModel(settings: fixture.settings, library: fixture.library) {
            readiness.ready ? fixture.downloader : nil
        }
        model.request(videoURL)
        try await #require(fixture.eventually { if case .choosing = model.phase { true } else { false } })
        readiness.ready = false
        model.startDownload()
        #expect(model.error?.message.contains("Settings → Tools") == true)
        model.dismissSheet()
        #expect(model.sheet == .download)
    }

    @Test func terminationWaitsForCleanupAndDiscardsQueuedWork() async throws {
        let fixture = try Fixture(mode: "hang")
        try await fixture.startHangingDownload(videoURL)
        fixture.model.request(otherURL)
        fixture.model.resolveConflict(cancelCurrent: false)
        await fixture.model.finishForTermination()

        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.queuedURL == nil)
        #expect(!fixture.model.hasPendingTask)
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
    let downloader: Downloader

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
    name=media
    case "$FAKE_MODE" in
      success)
        echo "[vidclipx:progress] downloading|50|100|NA|1000|1|NA|NA|avc1|none"
        printf 'media' > "$name.mp4"
        printf '{"id":"abc123XYZ_-","title":"Synthetic Test Clip","duration":212.5}' > "$name.info.json"
        echo "[vidclipx:file] $name.mp4"
        ;;
      fail)
        echo "ERROR: [youtube] abc123XYZ_-: Unable to extract nsig function code; please report this issue" >&2
        exit 1
        ;;
      hang)
        printf '{}' > "$name.info.json"
        printf 'partial' > "$name.mp4.part"
        echo "[vidclipx:progress] downloading|10|100|NA|1000|30|NA|NA|avc1|none"
        sleep 30 &
        wait
        ;;
    esac
    """#

    init(
        mode: String,
        scan: @escaping @Sendable (URL) async -> [LibraryVideo] = { LibraryScanner.scan($0) },
        fetch: @escaping @Sendable (Downloader, URL) async throws -> VideoMetadata = {
            try await $0.fetchMetadata(for: $1)
        }
    ) throws {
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
        library = LibraryModel(settings: settings, scan: scan)
        let tools = YtDlpTools(
            ytDlp: executable, ffmpegDirectory: root.appending(path: "ffmpeg-location"), deno: root.appending(path: "deno")
        )
        let downloader = Downloader(tools: tools, gracePeriod: .milliseconds(200), environment: [
            "PATH": "/usr/bin:/bin", "FAKE_ARGS": argumentsFile.path, "FAKE_JSON": jsonFile.path, "FAKE_MODE": mode,
        ])
        self.downloader = downloader
        model = DownloadModel(settings: settings, library: library, fetch: fetch) { downloader }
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


private actor TestGate {
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var pausedWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
            pausedWaiter?.resume()
            pausedWaiter = nil
        }
    }

    func waitUntilPaused() async {
        if releaseWaiter != nil { return }
        await withCheckedContinuation { pausedWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor FetchCalls {
    private var count = 0
    func record() -> Int {
        count += 1
        return count
    }
}


@MainActor
private final class ToolReadiness {
    var ready = true
}
