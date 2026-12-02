@preconcurrency import AVFoundation
import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing
import VidClipXCore
@testable import VidClipX

@MainActor
@Suite struct EditorModelTests {
    @Test func opensAFileThroughIngestAndRemembersIt() async throws {
        let fixture = try EditorFixture()
        let file = try fixture.file("clip.mkv")
        fixture.ingest.progress = [IngestProgress(stage: .remuxing, fraction: 0.5)]
        fixture.ingest.hold = true
        fixture.model.open(file)
        guard case let .opening(opening) = fixture.model.state else {
            Issue.record("Expected the opening state, got \(fixture.model.state)")
            return
        }
        #expect(opening.url.lastPathComponent == "clip.mkv")
        #expect(try await fixture.eventually { fixture.model.openingProgress == IngestProgress(stage: .remuxing, fraction: 0.5) })

        fixture.ingest.release()
        #expect(try await fixture.eventually { fixture.model.isReady })
        #expect(fixture.model.media?.source.lastPathComponent == "clip.mkv")
        #expect(fixture.model.player.isLoaded)
        #expect(fixture.model.player.lastFrame == 47)
        #expect(fixture.model.thumbnails != nil)
        #expect(fixture.recents.urls.map(\.lastPathComponent) == ["clip.mkv"])
        #expect(try await fixture.eventually { fixture.model.waveformLoaded })
        #expect(fixture.model.waveform?.peaks == [1, 2, 3])
        #expect(fixture.model.focusRequest > 0)
        #expect(fixture.model.hasPendingTask == false)
    }

    @Test func reopeningTheOpenFileDoesNothing() async throws {
        let fixture = try EditorFixture()
        let file = try fixture.file("clip.mp4")
        fixture.model.open(file)
        #expect(try await fixture.eventually { fixture.model.isReady })
        // Same file through a different spelling of its path.
        fixture.model.open(URL(filePath: file.deletingLastPathComponent().path + "/./clip.mp4"))
        #expect(fixture.model.isReady)
        #expect(fixture.ingest.calls == 1)
    }

    @Test func cancellingStopsIngestAndReturnsToEmpty() async throws {
        let fixture = try EditorFixture()
        fixture.ingest.hold = true
        fixture.model.open(try fixture.file("long.webm"))
        #expect(try await fixture.eventually { fixture.ingest.calls == 1 })
        fixture.model.cancelOpening()
        if case let .opening(opening) = fixture.model.state { #expect(opening.isCancelling) }
        #expect(try await fixture.eventually { fixture.model.state == .empty })
        #expect(fixture.ingest.sawCancellation)
        #expect(fixture.recents.urls.isEmpty)
        #expect(!fixture.model.player.isLoaded)
    }

    @Test func openingAnotherFileReplacesTheOneBeingIngested() async throws {
        let fixture = try EditorFixture()
        fixture.ingest.hold = true
        fixture.model.open(try fixture.file("first.webm"))
        #expect(try await fixture.eventually { fixture.ingest.calls == 1 })
        fixture.ingest.hold = false
        fixture.model.open(try fixture.file("second.mp4"))
        #expect(try await fixture.eventually { fixture.model.isReady })
        #expect(fixture.model.media?.source.lastPathComponent == "second.mp4")
        #expect(fixture.ingest.sawCancellation)
        #expect(fixture.recents.urls.map(\.lastPathComponent) == ["second.mp4"])
    }

    @Test func failuresShowTheErrorAndCanBeRetried() async throws {
        let fixture = try EditorFixture()
        fixture.ingest.failure = IngestError.noPlayableStreams
        let file = try fixture.file("broken.mkv")
        fixture.model.open(file)
        #expect(try await fixture.eventually {
            if case .failed = fixture.model.state { true } else { false }
        })
        guard case let .failed(failure) = fixture.model.state else { return }
        #expect(failure.message == IngestError.noPlayableStreams.description)
        #expect(fixture.recents.urls.isEmpty)

        fixture.ingest.failure = nil
        fixture.model.retry()
        #expect(try await fixture.eventually { fixture.model.isReady })
        #expect(fixture.ingest.calls == 2)
    }

    @Test func missingToolsFailWithAHint() throws {
        let fixture = try EditorFixture(toolsReady: false)
        fixture.model.open(try fixture.file("clip.mp4"))
        guard case let .failed(failure) = fixture.model.state else {
            Issue.record("Expected a failure")
            return
        }
        #expect(failure.message.contains("Settings → Tools"))
    }

    @Test func zoomRequestsOnlyApplyWithASource() async throws {
        let fixture = try EditorFixture()
        fixture.model.zoom(.zoomIn)
        #expect(fixture.model.zoomRequest == nil)
        fixture.model.open(try fixture.file("clip.mp4"))
        #expect(try await fixture.eventually { fixture.model.isReady })
        fixture.model.zoom(.zoomIn)
        fixture.model.zoom(.zoomOut)
        #expect(fixture.model.zoomRequest == EditorModel.ZoomRequest(id: 2, action: .zoomOut))
        fixture.model.close()
        #expect(fixture.model.state == .empty)
    }
}

@MainActor
@Suite struct RecentFilesModelTests {
    @Test func keepsTheTenNewestUniqueFilesAcrossLaunches() throws {
        let suite = "VidClipXTests.recents.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let recents = RecentFilesModel(defaults: defaults)
        for index in 0..<12 { recents.note(URL(filePath: "/tmp/v\(index).mp4")) }
        recents.note(URL(filePath: "/tmp/./v5.mp4"))
        #expect(recents.urls.count == 10)
        #expect(recents.urls.first?.lastPathComponent == "v5.mp4")
        #expect(recents.urls.filter { $0.lastPathComponent == "v5.mp4" }.count == 1)
        #expect(!recents.urls.contains { $0.lastPathComponent == "v0.mp4" })

        let relaunched = RecentFilesModel(defaults: defaults)
        #expect(relaunched.urls == recents.urls)
        relaunched.remove(URL(filePath: "/tmp/v5.mp4"))
        #expect(relaunched.urls.count == 9)
        relaunched.clear()
        #expect(RecentFilesModel(defaults: defaults).urls.isEmpty)
    }
}

@Suite struct TransportCommandTests {
    @Test func mapsTheEditorKeys() {
        func command(_ key: KeyEquivalent, _ characters: String, _ modifiers: EventModifiers = []) -> TransportCommand? {
            TransportCommand.command(key: key, characters: characters, modifiers: modifiers)
        }
        #expect(command(.space, " ") == .togglePlayback)
        #expect(command("j", "j") == .shuttleReverse)
        #expect(command("k", "k") == .stop)
        #expect(command("l", "L", .shift) == .shuttleForward)
        #expect(command(.leftArrow, "") == .stepFrames(-1))
        #expect(command(.rightArrow, "", .numericPad) == .stepFrames(1))
        #expect(command(.leftArrow, "", .shift) == .stepSeconds(-1))
        #expect(command(.rightArrow, "", [.shift, .numericPad]) == .stepSeconds(1))
        #expect(command(.home, "") == .goToStart)
        #expect(command(.end, "") == .goToEnd)
        #expect(command("=", "=", .command) == .zoomIn)
        #expect(command("+", "+", [.command, .shift]) == .zoomIn)
        #expect(command("-", "-", .command) == .zoomOut)
        #expect(command("j", "j", .command) == nil)
        #expect(command(.leftArrow, "", .option) == nil)
        #expect(command("x", "x") == nil)
    }

    @Test func mapsAppKitKeyEvents() throws {
        func event(_ characters: String, _ flags: NSEvent.ModifierFlags = [], keyCode: UInt16 = 0) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
            ))
        }
        let right = String(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!)
        let left = String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!)
        let home = String(UnicodeScalar(UInt16(NSHomeFunctionKey))!)
        #expect(TransportCommand.command(for: try event(right, [.numericPad, .function], keyCode: 124)) == .stepFrames(1))
        #expect(TransportCommand.command(for: try event(left, [.shift, .numericPad, .function], keyCode: 123)) == .stepSeconds(-1))
        #expect(TransportCommand.command(for: try event(home, .function, keyCode: 115)) == .goToStart)
        #expect(TransportCommand.command(for: try event(" ", keyCode: 49)) == .togglePlayback)
        #expect(TransportCommand.command(for: try event("l", keyCode: 37)) == .shuttleForward)
        #expect(TransportCommand.command(for: try event("=", .command, keyCode: 24)) == .zoomIn)
        #expect(TransportCommand.command(for: try event("q", keyCode: 12)) == nil)
    }
}

/// The real player on a synthetic file ingested with the managed tools.
@MainActor
@Suite(.enabled(if: AppMediaTools.paths != nil, "Managed ffmpeg/ffprobe are not installed"))
struct PlayerControllerTests {
    @Test func seeksAndStepsLandOnExactFrames() async throws {
        let fixture = try await PlayerFixture()
        let player = fixture.player
        #expect(player.lastFrame == 47)

        player.step(frames: 13)
        try await fixture.settle(on: 13)
        player.step(frames: -1)
        try await fixture.settle(on: 12)
        player.step(seconds: 1)
        try await fixture.settle(on: 36)
        player.step(seconds: -1)
        try await fixture.settle(on: 12)
        player.goToEnd()
        try await fixture.settle(on: 47)
        player.step(frames: 5)
        try await fixture.settle(on: 47)
        player.goToStart()
        try await fixture.settle(on: 0)
    }

    @Test func scrubbingCoalescesSeeksToTheLatestFrame() async throws {
        let fixture = try await PlayerFixture()
        let player = fixture.player
        player.beginScrubbing()
        for frame in Int64(0)...40 { player.scrub(toFrame: frame) }
        #expect(player.currentFrame == 40)
        player.endScrubbing()
        try await fixture.settle(on: 40)
        #expect(!player.isPlaying)
    }

    @Test func shuttleDoublesAndStops() async throws {
        let fixture = try await PlayerFixture()
        let player = fixture.player
        player.shuttleForward()
        #expect(player.rate == 1)
        player.shuttleForward()
        #expect(player.rate == 2)
        player.stop()
        #expect(player.rate == 0)
        #expect(fixture.player.player.rate == 0)
        player.togglePlayPause()
        #expect(player.isPlaying)
        player.togglePlayPause()
        #expect(!player.isPlaying)
    }
}

// MARK: - Fixtures

@MainActor
private final class EditorFixture {
    let root: URL
    let suite = "VidClipXTests.editor.\(UUID().uuidString)"
    let recents: RecentFilesModel
    let ingest = FakeIngest()
    let model: EditorModel

    init(toolsReady: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "vidclipx-editor-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        recents = RecentFilesModel(defaults: UserDefaults(suiteName: suite)!)
        let ingest = ingest
        let root = root
        model = EditorModel(
            recents: recents,
            loadWaveform: { _ in WaveformPeaks(sampleRate: 100, samplesPerPeak: 1, peaks: [1, 2, 3]) },
            makeIngest: {
                guard toolsReady else { return nil }
                return { url, progress in try await ingest.run(url, root: root, progress: progress) }
            }
        )
    }

    func file(_ name: String) throws -> URL {
        let url = root.appending(path: name)
        try Data("media".utf8).write(to: url)
        return url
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

/// Stands in for `MediaIngestor`: reports progress, optionally waits to be released or
/// cancelled, and returns a 2-second, 24 fps H.264 source.
private final class FakeIngest: Sendable {
    private struct State {
        var calls = 0
        var hold = false
        var released = false
        var sawCancellation = false
        var failure: IngestError?
        var progress: [IngestProgress] = []
    }

    private let state = Mutex(State())

    var calls: Int { state.withLock { $0.calls } }
    var sawCancellation: Bool { state.withLock { $0.sawCancellation } }
    var hold: Bool {
        get { state.withLock { $0.hold } }
        set { state.withLock { $0.hold = newValue } }
    }
    var failure: IngestError? {
        get { state.withLock { $0.failure } }
        set { state.withLock { $0.failure = newValue } }
    }
    var progress: [IngestProgress] {
        get { state.withLock { $0.progress } }
        set { state.withLock { $0.progress = newValue } }
    }

    func release() { state.withLock { $0.released = true } }

    func run(_ url: URL, root: URL, progress report: @Sendable (IngestProgress) -> Void) async throws -> IngestedMedia {
        let (updates, shouldHold) = state.withLock { state in
            state.calls += 1
            state.released = false
            return (state.progress, state.hold)
        }
        updates.forEach(report)
        if shouldHold {
            while !state.withLock({ $0.released }) {
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    state.withLock { $0.sawCancellation = true }
                    throw error
                }
            }
        }
        if let failure { throw failure }
        return Self.media(for: url, root: root)
    }

    static func media(for url: URL, root: URL) -> IngestedMedia {
        let probe = MediaProbe(
            streams: [
                MediaProbe.Stream(
                    index: 0, codecType: "video", codecName: "h264", codecTagString: "avc1", width: 320, height: 180,
                    rFrameRate: "24/1", avgFrameRate: "24/1", timeBase: "1/12288"
                ),
                MediaProbe.Stream(index: 1, codecType: "audio", codecName: "aac", sampleRate: "48000", channels: 2),
            ],
            format: MediaProbe.Format(formatName: "mov,mp4,m4a,3gp,3g2,mj2", duration: "2.000000")
        )
        let path = EditorModel.canonicalPath(url)
        let record = IngestRecord(
            fingerprint: SourceFingerprint(path: path, size: 5, modifiedSeconds: 1, modifiedNanoseconds: 0),
            info: MediaInfo(probe: probe), plan: .direct,
            keyframes: KeyframeIndex(
                streamIndex: 0, timeBase: RationalTime(value: 1, timescale: 12288), keyframePTS: [0, 6144, 12288, 18432],
                packetCount: 48
            )
        )
        return IngestedMedia(
            source: URL(filePath: path), previewURL: URL(filePath: path), record: record,
            cache: MediaCacheEntry(directory: root.appending(path: "cache/\(url.lastPathComponent)"))
        )
    }
}

private enum AppMediaTools {
    static let paths: ToolPaths? = {
        guard let manifest = try? ToolManifest.bundled() else { return nil }
        func path(_ id: ToolID) -> URL {
            ToolManager.defaultRoot.appending(path: id.rawValue).appending(path: manifest[id]?.version ?? "")
                .appending(path: manifest[id]?.executable ?? "")
        }
        let (ffmpeg, ffprobe) = (path(.ffmpeg), path(.ffprobe))
        guard FileManager.default.isExecutableFile(atPath: ffmpeg.path),
              FileManager.default.isExecutableFile(atPath: ffprobe.path) else { return nil }
        return ToolPaths(ytDlp: URL(filePath: "/nonexistent"), ffmpeg: ffmpeg, ffprobe: ffprobe, deno: URL(filePath: "/nonexistent"))
    }()
}

@MainActor
private final class PlayerFixture {
    let root: URL
    let player = PlayerController()
    let media: IngestedMedia

    init() async throws {
        let tools = try #require(AppMediaTools.paths)
        root = FileManager.default.temporaryDirectory.appending(path: "vidclipx-player-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // 24 fps H.264 in Matroska, so the player reads a remux whose timestamps were rounded to milliseconds.
        let source = root.appending(path: "clip.mkv")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "2",
            "-c:v", "libx264", "-g", "12", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", source.path,
        ]), timeout: .seconds(60))
        let ingestor = MediaIngestor(
            ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, cache: MediaCache(root: root.appending(path: "cache"))
        )
        media = try await ingestor.ingest(source)
        player.load(media)
        let item = try #require(player.player.currentItem)
        let deadline = ContinuousClock.now + .seconds(10)
        while item.status != .readyToPlay, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(item.status == .readyToPlay)
    }

    /// Waits for the seek to finish and checks both the model and AVPlayer's own clock.
    func settle(on frame: Int64, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(player.currentFrame == frame, sourceLocation: sourceLocation)
        let deadline = ContinuousClock.now + .seconds(5)
        var actual: Int64 = -1
        while ContinuousClock.now < deadline {
            actual = player.grid.frame(at: player.player.currentTime())
            if actual == frame { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(actual == frame, "AVPlayer is on frame \(actual)", sourceLocation: sourceLocation)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }
}

extension EditorModel {
    var openingProgress: IngestProgress? {
        if case let .opening(opening) = state { opening.progress } else { nil }
    }
}
