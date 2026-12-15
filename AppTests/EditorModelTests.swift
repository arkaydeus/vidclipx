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
        #expect(try await fixture.eventually { fixture.recents.urls.map(\.lastPathComponent) == ["clip.mkv"] })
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
        #expect(try await fixture.eventually { fixture.recents.urls.map(\.lastPathComponent) == ["second.mp4"] })
    }

    @Test func menuRecentDropAndLibraryRoutesUseTheEditor() async throws {
        let fixture = try EditorFixture()
        let menuFile = try fixture.file("menu.mov")
        let droppedFile = try fixture.file("dropped.mov")
        let libraryFile = try fixture.file("library.mov")

        fixture.model.showOpenPanel { menuFile }
        try await #require(fixture.eventually { fixture.recents.urls.count == 1 })
        #expect(fixture.model.sourceURL?.path == menuFile.resolvingSymlinksInPath().path)
        fixture.model.close()

        fixture.model.openRecent(try #require(fixture.recents.urls.first))
        try await #require(fixture.eventually { fixture.model.isReady })
        #expect(fixture.model.sourceURL?.lastPathComponent == "menu.mov")

        let web = URL(string: "https://example.invalid/")!
        #expect(!fixture.model.openDroppedFile(in: [web]))
        #expect(fixture.model.openDroppedFile(in: [web, droppedFile]))
        try await #require(fixture.eventually { fixture.model.isReady })
        #expect(fixture.model.sourceURL?.lastPathComponent == "dropped.mov")

        let settings = DownloadSettingsModel(defaults: UserDefaults(suiteName: fixture.suite)!)
        settings.libraryFolder = libraryFile.deletingLastPathComponent()
        let library = LibraryModel(settings: settings)
        await library.refresh()
        library.select(fileNamed: libraryFile.lastPathComponent)
        library.openSelection(library.selection, in: fixture.model)
        try await #require(fixture.eventually { fixture.model.isReady })
        #expect(fixture.model.sourceURL?.lastPathComponent == "library.mov")
        #expect(fixture.ingest.calls == 4)
    }

    @Test func aCancelledQueuedOpenReturnsToEmptyAndAllowsReopen() async throws {
        let fixture = try EditorFixture()
        fixture.ingest.hold = true
        fixture.ingest.holdCleanup = true
        fixture.model.open(try fixture.file("first.mkv"))
        try await #require(fixture.eventually { fixture.ingest.calls == 1 })

        let replacement = try fixture.file("replacement.mkv")
        fixture.model.open(replacement)
        fixture.model.cancelOpening()
        try await #require(fixture.eventually { fixture.ingest.sawCancellation })
        #expect(fixture.model.hasPendingTask)
        fixture.ingest.hold = false
        fixture.ingest.release()
        try await #require(fixture.eventually { fixture.model.state == .empty })
        #expect(fixture.ingest.calls == 1)

        fixture.model.open(replacement)
        try await #require(fixture.eventually { fixture.model.isReady })
        #expect(fixture.ingest.calls == 2)
    }

    @Test func aSameFileReopenReplacesAnOpenBeingCancelled() async throws {
        let fixture = try EditorFixture()
        fixture.ingest.hold = true
        fixture.ingest.holdCleanup = true
        let file = try fixture.file("same.mkv")
        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.ingest.calls == 1 })
        fixture.model.cancelOpening()
        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.ingest.sawCancellation })
        fixture.ingest.hold = false
        fixture.ingest.release()
        try await #require(fixture.eventually { fixture.model.isReady })
        #expect(fixture.ingest.calls == 2)
    }

    @Test func cancellationDiscardsLateSuccessAndCloseRetainsPendingCleanup() async throws {
        let fixture = try EditorFixture()
        fixture.ingest.hold = true
        fixture.ingest.holdCleanup = true
        fixture.ingest.succeedAfterCancellation = true
        let file = try fixture.file("late.mkv")
        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.ingest.calls == 1 })
        fixture.model.cancelOpening()
        try await #require(fixture.eventually { fixture.ingest.sawCancellation })
        fixture.ingest.release()
        try await #require(fixture.eventually { !fixture.model.hasPendingTask })
        #expect(fixture.model.state == .empty)
        #expect(fixture.recents.urls.isEmpty)

        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.ingest.calls == 2 })
        fixture.model.close()
        #expect(fixture.model.state == .empty)
        #expect(fixture.model.hasPendingTask)
        fixture.ingest.release()
        await fixture.model.finishForTermination()
        #expect(!fixture.model.hasPendingTask)
        fixture.model.open(file)
        #expect(fixture.model.state == .empty)
    }

    @Test func reopeningAChangedOrDeletedSourceRevalidatesTheFingerprint() async throws {
        let fixture = try EditorFixture()
        let file = try fixture.file("revised.mov")
        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.model.isReady })
        let fingerprint = try #require(fixture.model.media?.record.fingerprint)
        try Data("replaced media".utf8).write(to: file, options: .atomic)
        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.model.isReady && fixture.ingest.calls == 2 })
        #expect(fixture.model.media?.record.fingerprint != fingerprint)
        try FileManager.default.removeItem(at: file)
        fixture.model.open(file)
        try await #require(fixture.eventually { fixture.model.replacementFailure != nil })
        #expect(fixture.model.isReady)
        #expect(fixture.model.sourceURL?.lastPathComponent == file.lastPathComponent)
    }

    @Test func switchingAndClosingCancelWaveformBeforeContinuing() async throws {
        let cancelled = Mutex<[String]>([])
        let started = Mutex<[String]>([])
        let fixture = try EditorFixture(loadWaveform: { media in
            started.withLock { $0.append(media.source.lastPathComponent) }
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancelled.withLock { $0.append(media.source.lastPathComponent) }
                throw error
            }
            return nil
        })
        fixture.model.open(try fixture.file("first.mov"))
        try await #require(fixture.eventually { started.withLock { $0 == ["first.mov"] } })
        fixture.model.open(try fixture.file("second.mov"))
        try await #require(fixture.eventually { started.withLock { $0 == ["first.mov", "second.mov"] } })
        #expect(cancelled.withLock { $0 == ["first.mov"] })
        fixture.model.close()
        try await #require(fixture.eventually { !fixture.model.hasPendingTask })
        #expect(cancelled.withLock { $0 == ["first.mov", "second.mov"] })
    }

    @Test func aMissingPreviewShowsAnErrorAndRetryCanLoadIt() async throws {
        let fixture = try EditorFixture(playablePreview: false)
        fixture.model.open(try fixture.file("missing-preview.mov"))
        try await #require(fixture.eventually {
            if case .failed = fixture.model.state { true } else { false }
        })
        guard case let .failed(failure) = fixture.model.state else { return }
        #expect(failure.message.contains("couldn’t play the preview"))
        #expect(!fixture.model.player.isLoaded)
        #expect(fixture.recents.urls.isEmpty)
        try fixture.writePreview()
        fixture.model.retry()
        try await #require(fixture.eventually { fixture.recents.urls.count == 1 })
        #expect(fixture.model.isReady)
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

    @Test func openingAReplacementPausesTheRetainedPlayer() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        editor.open(try fixture.file("original.mov"))
        try await #require(fixture.eventually { editor.isReady })
        let item = try #require(editor.player.player.currentItem)
        editor.player.shuttleForward()
        #expect(editor.player.rate > 0)
        fixture.ingest.hold = true
        editor.open(try fixture.file("replacement.mov"))
        try await #require(fixture.eventually { fixture.ingest.calls == 2 })
        #expect(editor.player.player.currentItem === item)
        #expect(editor.player.rate == 0)
        #expect(editor.player.player.rate == 0)
        editor.cancelOpening()
        try await #require(fixture.eventually { editor.isReady && !editor.hasPendingTask })
    }

    @Test func corruptOrCancelledReplacementPreservesTheEditAndHistory() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        // The player stays on the source preview throughout.
        editor.buildEditedPreview = EditorFixture.neverBuild
        editor.open(try fixture.file("original.mov"))
        try await #require(fixture.eventually { editor.isReady })
        editor.seek(toEditedFrame: 6)
        editor.splitAtPlayhead()
        editor.setMasterGain(Decibels(6))
        editor.undoManager.undo()
        let edit = editor.edit
        let item = editor.player.player.currentItem
        let replacement = try fixture.file("replacement.mov")

        fixture.ingest.failure = IngestError.noPlayableStreams
        editor.open(replacement)
        try await #require(fixture.eventually { editor.replacementFailure != nil })
        #expect(editor.sourceURL?.lastPathComponent == "original.mov")
        #expect(editor.player.player.currentItem === item)
        #expect(editor.edit == edit)
        #expect(editor.undoManager.canUndo && editor.undoManager.canRedo)

        fixture.ingest.failure = nil
        fixture.ingest.previewOverride = fixture.root.appending(path: "missing-preview.wav")
        editor.retry()
        try await #require(fixture.eventually { editor.replacementFailure != nil })
        #expect(editor.player.player.currentItem === item)
        #expect(editor.edit == edit)

        fixture.ingest.previewOverride = nil
        fixture.ingest.hold = true
        editor.retry()
        try await #require(fixture.eventually { fixture.ingest.calls == 4 })
        editor.cancelOpening()
        try await #require(fixture.eventually { editor.isReady && !editor.hasPendingTask })
        #expect(editor.sourceURL?.lastPathComponent == "original.mov")
        #expect(editor.player.player.currentItem === item)
        #expect(editor.edit == edit)
        editor.undoManager.redo()
        #expect(editor.edit.masterGain == Decibels(6))
    }

    @Test func sourcePlaybackFailureRetainsTheEditAndUndoAcrossRetry() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        // The player stays on the source preview, whose failure closes the source.
        editor.buildEditedPreview = EditorFixture.neverBuild
        editor.open(try fixture.file("original.mov"))
        try await #require(fixture.eventually { fixture.recents.urls.count == 1 })
        editor.seek(toEditedFrame: 4)
        editor.splitAtPlayhead()
        let id = try #require(editor.selectedRangeID)
        editor.setGain(Decibels(6), ofRange: id)
        editor.setFade(.end, ofRange: id, to: RationalTime(value: 1, timescale: 10))
        editor.setMasterGain(Decibels(3))
        editor.undoManager.undo()
        let edit = editor.edit
        editor.seek(toSourceFrame: 20)
        let item = try #require(editor.player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)

        guard case .failed = editor.state else {
            Issue.record("Expected the playback failure to be visible")
            return
        }
        #expect(!editor.player.isLoaded)
        #expect(editor.edit == edit)
        editor.retry()
        try await #require(fixture.eventually { editor.isReady })
        #expect(editor.edit == edit)
        #expect(editor.playheadSourceFrame == 20)
        editor.undoManager.redo()
        #expect(editor.edit.masterGain == Decibels(3))
        editor.undoManager.undo()
        editor.undoManager.undo()
        #expect(editor.edit.range(id: id)?.fadeOut == nil)
        #expect(editor.edit.range(id: id)?.gain == Decibels(6))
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
        fixture.model.open(try fixture.file("another.mp4"))
        try await #require(fixture.eventually { fixture.model.isReady })
        #expect(fixture.model.zoomRequest == nil)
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
@Suite struct PlayerStartTests {
    @Test(arguments: [false, true])
    func openingHomeAndReplaySeekToOrigin(edited: Bool) async throws {
        var seekTimes: [CMTime] = []
        let player = PlayerController { player, time, completion in
            seekTimes.append(time)
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: completion)
        }
        let origin: Int64 = edited ? 0 : 2
        let grid = FrameGrid(
            rate: FrameRate("24")!, presentationTimes: [
                RationalTime(value: origin, timescale: 2), RationalTime(value: origin + 1, timescale: 2),
            ], videoEnd: RationalTime(value: origin + 2, timescale: 2)
        )
        let fixture = try EditorFixture()
        let source = AVURLAsset(url: fixture.root.appending(path: "preview.wav"))
        let asset: AVAsset
        if edited {
            let composition = AVMutableComposition()
            let audio = try #require(try await source.loadTracks(withMediaType: .audio).first)
            let track = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(try await audio.load(.timeRange), of: audio, at: .zero)
            asset = composition
        } else {
            asset = source
        }
        player.load(AVPlayerItem(asset: asset), grid: grid, duration: grid.videoEnd)
        #expect(seekTimes == [.zero])
        player.goToEnd()
        let interior = grid.seekTime(forFrame: 1).cmTime
        try await #require(fixture.eventually { player.player.currentTime() == interior })
        player.goToStart()
        try await #require(fixture.eventually { player.player.currentTime() == .zero })
        #expect(seekTimes.last == .zero)
        player.seek(toFrame: 0)
        let firstFrameInterior = grid.seekTime(forFrame: 0).cmTime
        try await #require(fixture.eventually { player.player.currentTime() == firstFrameInterior })
        #expect(seekTimes.last == firstFrameInterior)

        player.goToEnd()
        try await #require(fixture.eventually { player.player.currentTime() == interior })
        let attempts = seekTimes.count
        player.togglePlayPause() // Replay at the endpoint.
        try await #require(fixture.eventually { seekTimes.count > attempts })
        #expect(seekTimes[attempts] == .zero)
        player.stop()
    }
}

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

    @Test(arguments: [false, true])
    func scrubbingToThePlaybackEndpointKeepsTheFinalSeek(reverse: Bool) async throws {
        let fixture = try await PlayerFixture()
        let player = fixture.player
        if reverse {
            try #require(player.player.currentItem?.canPlayReverse == true)
            player.seek(toFrame: 30)
            try await fixture.settle(on: 30)
            player.shuttleReverse()
        } else {
            player.shuttleForward()
        }
        #expect(player.rate == (reverse ? -1 : 1))
        player.beginScrubbing()
        let endpoint = reverse ? 0 : player.lastFrame
        player.scrub(toFrame: endpoint)
        player.endScrubbing()
        try await fixture.settle(on: endpoint)
        #expect(player.rate == 0)
        #expect(player.player.rate == 0)
    }

    @Test func delayedSeekFromUnloadedItemCannotDrainReplacementQueue() async throws {
        let fixture = try await PlayerFixture()
        var calls: [(time: CMTime, completion: @Sendable (Bool) -> Void)] = []
        let player = PlayerController { _, time, completion in calls.append((time, completion)) }
        player.load(fixture.media)
        player.load(fixture.media)
        player.seek(toFrame: 12)
        player.seek(toFrame: 19)
        try #require(calls.count == 2)
        calls[0].completion(false)
        await Task { @MainActor in }.value
        #expect(calls.count == 2)
        calls[1].completion(true)
        await Task { @MainActor in }.value
        try #require(calls.count == 3)
        #expect(player.grid.frame(at: calls[2].time) == 19)
        calls[2].completion(true)
    }

    @Test func endAndExternalPauseSettleTheCurrentFrame() async throws {
        let fixture = try await PlayerFixture()
        let player = fixture.player
        player.shuttleForward()
        try await #require(fixture.eventually { player.currentFrame > 1 })
        player.player.pause()
        try await #require(fixture.eventually { player.rate == 0 })
        try await fixture.settle(on: player.currentFrame)

        player.seek(toFrame: player.lastFrame - 4)
        try await fixture.settle(on: player.lastFrame - 4)
        player.shuttleForward()
        try await #require(fixture.eventually { player.rate == 0 })
        try await fixture.settle(on: player.lastFrame)
    }

    @Test func realPlayerStepsThroughVariablePresentationTimes() async throws {
        let fixture = try await PlayerFixture(sourceKind: .variableRate)
        let player = fixture.player
        #expect(player.grid.presentationTimes?.map(\.seconds) == [0, 0.1, 0.9])
        #expect(player.lastFrame == 2)
        try await fixture.settle(on: 0)
        for frame in Int64(1)...2 {
            player.step(frames: 1)
            try await fixture.settle(on: frame)
        }
        player.goToStart()
        try await fixture.settle(on: 0)
    }

    @Test func nonzeroSourcePTSUseTheRemuxTimelineInPlayerAndCanvas() async throws {
        let fixture = try await PlayerFixture(sourceKind: .transportStream)
        let media = fixture.media
        let player = fixture.player
        #expect(try #require(media.keyframes.times.first).seconds > 1)
        let content = TimelineContent(media: media, lastFrame: player.lastFrame)
        let canvas = TimelineCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 158))
        canvas.content = content
        canvas.pointsPerSecond = 200
        // The whole-source section starts at the first frame, which the edited timeline puts at 0.
        canvas.editState = TimelineEditState(layout: EditedLayout(
            edit: .wholeSource(in: content.editBounds), bounds: content.editBounds
        ))
        #expect(content.editBounds.boundary(ofFrame: 0) == player.grid.time(ofFrame: 0))
        #expect(canvas.keyframePositions(in: canvas.bounds).first == 0.5)
        player.step(frames: 1)
        try await fixture.settle(on: 1)
        player.goToEnd()
        try await fixture.settle(on: player.lastFrame)
    }

    @Test func shuttleDoublesAndStops() async throws {
        let fixture = try await PlayerFixture()
        let player = fixture.player
        player.shuttleForward()
        #expect(player.rate == 1)
        player.shuttleForward()
        #expect(player.rate == 2)
        player.shuttleForward()
        // AVFoundation can update its capability asynchronously while playback is starting.
        #expect([2, 4].contains(player.rate))
        player.stop()
        #expect(player.rate == 0)
        #expect(fixture.player.player.rate == 0)
        player.togglePlayPause()
        #expect(player.isPlaying)
        player.togglePlayPause()
        #expect(!player.isPlaying)
    }
}

@MainActor
@Suite struct TimelineViewTests {
    @Test func zoomKeepsTheVisiblePlayheadAnchoredAndResetsForANewSource() async throws {
        let fixture = try EditorFixture()
        let timeline = TimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 158))
        fixture.model.open(try fixture.file("first.mov"))
        try await #require(fixture.eventually { fixture.model.isReady })
        let content = try #require(fixture.model.timelineContent)
        timeline.configure(content: content, thumbnails: nil)
        timeline.movePlayhead(to: 24, isPlaying: false)
        let anchor = timeline.canvas.playheadX - timeline.contentView.bounds.minX
        let fitted = timeline.canvas.pointsPerSecond
        fixture.model.zoom(.zoomIn)
        timeline.apply(try #require(fixture.model.zoomRequest))
        #expect(timeline.canvas.pointsPerSecond == fitted * 2)
        #expect(abs(timeline.canvas.playheadX - timeline.contentView.bounds.minX - anchor) <= 1)
        timeline.apply(try #require(fixture.model.zoomRequest))
        #expect(timeline.canvas.pointsPerSecond == fitted * 2)

        fixture.model.open(try fixture.file("second.mov"))
        try await #require(fixture.eventually { fixture.model.isReady })
        timeline.configure(content: try #require(fixture.model.timelineContent), thumbnails: nil)
        #expect(timeline.canvas.pointsPerSecond == fitted)
        #expect(timeline.contentView.bounds.minX == 0)
        #expect(fixture.model.zoomRequest == nil)
    }

    @Test func rulerAndKeyframeMarksUseVisibleTimelineCoordinates() async throws {
        let fixture = try EditorFixture()
        fixture.model.open(try fixture.file("ticks.mov"))
        try await #require(fixture.eventually { fixture.model.isReady })
        let content = try #require(fixture.model.timelineContent)
        let canvas = TimelineCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 158))
        canvas.content = content
        canvas.editState = TimelineEditState(layout: fixture.model.layout)
        canvas.pointsPerSecond = 200
        let step = TimelineCanvas.rulerStep(pointsPerSecond: 200, frameDuration: 1 / 24)
        #expect(abs(step.seconds - 10.0 / 24) < 0.000_001)
        #expect(step.minorDivisions == 10)
        #expect(canvas.keyframePositions(in: NSRect(x: 96, y: 0, width: 110, height: 20)) == [100.5, 200.5])
        let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= 400)
    }

    @Test func filmstripUsesDisplayOrientationForRotatedVideo() async throws {
        guard AppMediaTools.paths != nil else { return }
        let fixture = try await PlayerFixture(sourceKind: .rotated)
        let thumbnails = ThumbnailProvider(media: fixture.media)
        #expect(abs(thumbnails.aspectRatio - 9.0 / 16) < 0.001)
    }

    @Test func thumbnailUpdatesRunOnMainAndUseLeastRecentlyUsedEviction() async throws {
        let fixture = try EditorFixture()
        let media = try FakeIngest.media(for: fixture.file("tiles.mov"), root: fixture.root)
        let gate = ThumbnailGate()
        let provider = ThumbnailProvider(media: media, memoryLimit: 2, concurrency: 1) { try await gate.image($0) }
        var updates = 0
        provider.onUpdate = {
            #expect(Thread.isMainThread)
            updates += 1
        }
        for frame: Int64 in 0...1 {
            #expect(provider.image(forFrame: frame) == nil)
            try await #require(fixture.eventually { gate.started.withLock { $0.contains(frame) } })
            await gate.release(frame)
            try await #require(fixture.eventually { updates == Int(frame + 1) })
        }
        #expect(provider.image(forFrame: 0) != nil) // Touch frame 0 to keep it.
        #expect(provider.image(forFrame: 2) == nil)
        try await #require(fixture.eventually { gate.started.withLock { $0.contains(2) } })
        await gate.release(2)
        try await #require(fixture.eventually { updates == 3 })
        #expect(provider.placeholder(forFrame: 1, startingAt: 0) === provider.image(forFrame: 0))
        #expect(provider.placeholder(forFrame: 1, startingAt: 1) == nil)
        #expect(provider.image(forFrame: 1) == nil) // Frame 1 was evicted.

        try await #require(fixture.eventually { gate.started.withLock { $0.last == 1 && $0.count == 4 } })
        #expect(provider.image(forFrame: 3) == nil)
        provider.stop()
        await gate.release(1)
        try await #require(fixture.eventually { gate.cancelled.withLock { $0 == [1] } })
        #expect(updates == 3)
        #expect(gate.started.withLock { !$0.contains(3) })
        #expect(provider.image(forFrame: 1) == nil)
    }

    @Test func filmstripLimitsConcurrentCallsPrioritizesNewTilesAndEvictsOldImages() async throws {
        let fixture = try EditorFixture()
        let media = try FakeIngest.media(for: fixture.file("tiles.mov"), root: fixture.root)
        let gate = ThumbnailGate()
        let provider = ThumbnailProvider(media: media, memoryLimit: 2, concurrency: 2) { frame in
            try await gate.image(frame)
        }
        for frame in Int64(0)...3 { #expect(provider.image(forFrame: frame) == nil) }
        #expect(provider.image(forFrame: 0) == nil)
        try await #require(fixture.eventually { gate.started.withLock { Set($0) == [0, 1] } })

        provider.beginPass() // Frames 2 and 3 are no longer visible.
        #expect(provider.image(forFrame: 4) == nil)
        #expect(provider.image(forFrame: 5) == nil)
        await gate.release(0)
        try await #require(fixture.eventually { gate.started.withLock { $0.contains(5) } })
        #expect(provider.image(forFrame: 0) != nil)
        #expect(gate.started.withLock { !$0.contains(4) })
        await gate.release(1)
        try await #require(fixture.eventually { gate.started.withLock { $0.contains(4) } })
        await gate.release(5)
        try await #require(fixture.eventually { provider.image(forFrame: 5) != nil })
        #expect(provider.placeholder(forFrame: 0, startingAt: 0) == nil)
        #expect(provider.placeholder(forFrame: 3, startingAt: 0) != nil)
        await gate.release(4)
        try await #require(fixture.eventually { provider.image(forFrame: 4) != nil })
        #expect(gate.started.withLock { Set($0) == [0, 1, 4, 5] && $0.count == 4 })
        provider.stop()
    }
}

private actor ThumbnailGate {
    nonisolated let started = Mutex<[Int64]>([])
    nonisolated let cancelled = Mutex<[Int64]>([])
    private var pending: [Int64: CheckedContinuation<Void, Never>] = [:]

    func image(_ frame: Int64) async throws -> CGImage {
        await withCheckedContinuation {
            pending[frame] = $0
            started.withLock { $0.append(frame) }
        }
        if Task.isCancelled {
            cancelled.withLock { $0.append(frame) }
            throw CancellationError()
        }
        let context = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    func release(_ frame: Int64) { pending.removeValue(forKey: frame)?.resume() }
}

// MARK: - Fixtures

@MainActor
final class EditorFixture {
    let root: URL
    let suite = "VidClipXTests.editor.\(UUID().uuidString)"
    let recents: RecentFilesModel
    let editingSettings: EditingSettingsModel
    let ingest = FakeIngest()
    let model: EditorModel

    /// `startsEmpty`: a source opens with no sections instead of one covering it (for tests
    /// that build their own sections with `addRange`).
    init(
        toolsReady: Bool = true, playablePreview: Bool = true, startsEmpty: Bool = false,
        loadWaveform: @escaping @Sendable (IngestedMedia) async throws -> WaveformPeaks? = { _ in
            WaveformPeaks(sampleRate: 100, samplesPerPeak: 1, peaks: [1, 2, 3])
        },
        canIngest: @escaping @MainActor () -> Bool = { true }
    ) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "vidclipx-editor-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        recents = RecentFilesModel(defaults: UserDefaults(suiteName: suite)!)
        editingSettings = EditingSettingsModel(defaults: UserDefaults(suiteName: suite)!)
        let ingest = ingest
        let root = root
        model = EditorModel(
            recents: recents,
            editingSettings: editingSettings,
            loadWaveform: loadWaveform,
            makeIngest: {
                guard toolsReady, canIngest() else { return nil }
                return { url, progress in try await ingest.run(url, root: root, progress: progress) }
            }
        )
        if startsEmpty { model.makeInitialEdit = { _, fade in EditModel(defaultFade: fade) } }
        if playablePreview { try writePreview() }
    }

    /// Keeps the player on the source: the edited clip's composition is never built.
    static let neverBuild: (EditedPreviewBuilder, EditedTimeline) async throws -> EditedPreviewBuilder.Preview = { _, _ in
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }

    func writePreview() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        pcm.frameLength = pcm.frameCapacity
        pcm.floatChannelData?[0].update(repeating: 0, count: Int(pcm.frameLength))
        let file = try AVAudioFile(forWriting: root.appending(path: "preview.wav"), settings: format.settings)
        try file.write(from: pcm)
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
final class FakeIngest: Sendable {
    private struct State {
        var calls = 0
        var hold = false
        var released = false
        var sawCancellation = false
        var holdCleanup = false
        var succeedAfterCancellation = false
        var failure: IngestError?
        var previewOverride: URL?
        var mediaInfoOverride: MediaInfo?
        var progress: [IngestProgress] = []
        var frameRate: Int64 = 24
        var seconds: Int64 = 2
    }

    private let state = Mutex(State())

    var calls: Int { state.withLock { $0.calls } }
    var sawCancellation: Bool { state.withLock { $0.sawCancellation } }
    var hold: Bool {
        get { state.withLock { $0.hold } }
        set { state.withLock { $0.hold = newValue } }
    }
    var holdCleanup: Bool {
        get { state.withLock { $0.holdCleanup } }
        set { state.withLock { $0.holdCleanup = newValue } }
    }
    var succeedAfterCancellation: Bool {
        get { state.withLock { $0.succeedAfterCancellation } }
        set { state.withLock { $0.succeedAfterCancellation = newValue } }
    }
    var failure: IngestError? {
        get { state.withLock { $0.failure } }
        set { state.withLock { $0.failure = newValue } }
    }
    var previewOverride: URL? {
        get { state.withLock { $0.previewOverride } }
        set { state.withLock { $0.previewOverride = newValue } }
    }
    var mediaInfoOverride: MediaInfo? {
        get { state.withLock { $0.mediaInfoOverride } }
        set { state.withLock { $0.mediaInfoOverride = newValue } }
    }
    var progress: [IngestProgress] {
        get { state.withLock { $0.progress } }
        set { state.withLock { $0.progress = newValue } }
    }
    /// The frame rate and length of the sources returned from now on.
    var frameRate: Int64 {
        get { state.withLock { $0.frameRate } }
        set { state.withLock { $0.frameRate = newValue } }
    }
    var seconds: Int64 {
        get { state.withLock { $0.seconds } }
        set { state.withLock { $0.seconds = newValue } }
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
                    if holdCleanup {
                        // Model a process-reaping wait that is independent of cancellation.
                        await Task.detached { [self] in
                            while !state.withLock({ $0.released }) { try? await Task.sleep(for: .milliseconds(5)) }
                        }.value
                    }
                    if succeedAfterCancellation { break }
                    throw error
                }
            }
        }
        if let failure { throw failure }
        var media = try Self.media(for: url, root: root, frameRate: frameRate, seconds: seconds)
        if let previewOverride { media.previewURL = previewOverride }
        if let mediaInfoOverride { media.record.info = mediaInfoOverride }
        return media
    }

    static func media(for url: URL, root: URL, frameRate: Int64 = 24, seconds: Int64 = 2) throws -> IngestedMedia {
        var video = MediaProbe.Stream(
            index: 0, codecType: "video", codecName: "h264", codecTagString: "avc1", width: 320, height: 180,
            rFrameRate: "\(frameRate)/1", avgFrameRate: "\(frameRate)/1", timeBase: "1/12288"
        )
        // As ffprobe reports a typical H.264 source, so passthrough can re-encode its cuts.
        video.profile = "High"
        video.pixelFormat = "yuv420p"
        let probe = MediaProbe(
            streams: [
                video,
                MediaProbe.Stream(index: 1, codecType: "audio", codecName: "aac", sampleRate: "48000", channels: 2),
            ],
            format: MediaProbe.Format(formatName: "mov,mp4,m4a,3gp,3g2,mj2", duration: "\(seconds).000000")
        )
        let path = EditorModel.canonicalPath(url)
        let record = IngestRecord(
            fingerprint: try SourceFingerprint.of(url),
            info: MediaInfo(probe: probe), plan: .direct,
            keyframes: KeyframeIndex(
                streamIndex: 0, timeBase: RationalTime(value: 1, timescale: 12288),
                keyframePTS: stride(from: 0, to: 12288 * seconds, by: 6144).map { $0 },
                packetCount: frameRate * seconds
            )
        )
        return IngestedMedia(
            source: URL(filePath: path), previewURL: root.appending(path: "preview.wav"), record: record,
            cache: MediaCacheEntry(directory: root.appending(path: "cache/\(url.lastPathComponent)"))
        )
    }
}

enum AppMediaTools {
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

    enum SourceKind {
        case matroska, variableRate, rotated, transportStream
    }

    init(sourceKind: SourceKind = .matroska) async throws {
        let tools = try #require(AppMediaTools.paths)
        root = FileManager.default.temporaryDirectory.appending(path: "vidclipx-player-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let name = switch sourceKind {
        case .matroska: "clip.mkv"
        case .transportStream: "clip.ts"
        case .variableRate, .rotated: "clip.mp4"
        }
        let source = root.appending(path: name)
        if sourceKind == .variableRate {
            _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
                "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=1",
                "-vf", "select=eq(n\\,0)+eq(n\\,1)+eq(n\\,9)", "-fps_mode", "vfr",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path,
            ]), timeout: .seconds(60))
        } else {
            let needsSecondPass = sourceKind == .rotated || sourceKind == .transportStream
            let encoded = needsSecondPass ? root.appending(path: "original.mp4") : source
            // The MKV fixture stores timestamps at millisecond precision before remuxing.
            _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
                "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "2",
                "-c:v", "libx264", "-g", "12", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", encoded.path,
            ]), timeout: .seconds(60))
            if needsSecondPass {
                let rotation = sourceKind == .rotated ? ["-display_rotation", "90"] : []
                _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
                    "-nostdin", "-v", "error",
                ] + rotation + ["-i", encoded.path, "-c", "copy", source.path]))
            }
        }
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

    func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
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
