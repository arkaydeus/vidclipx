@preconcurrency import AVFoundation
import AppKit
import Foundation
import SwiftUI
import Testing
import VidClipXCore
@testable import VidClipX

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

/// Cutting, undo and the Edited preview in `EditorModel` (spec §4.4–4.6). The fake source is
/// 2 s at 24 fps (frames 0…47) with a silent WAV preview.
@MainActor
@Suite struct EditingTests {
    private func openFixture() async throws -> EditorFixture {
        let fixture = try EditorFixture()
        fixture.model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { fixture.model.isReady })
        return fixture
    }

    @Test func pressingIThenOAddsAFrameSnappedRangeAndSelectsIt() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.player.seek(toFrame: 12)
        #expect(model.perform(.markIn))
        #expect(model.markIn == 12)
        #expect(model.edit.isEmpty)
        model.player.seek(toFrame: 30)
        #expect(model.perform(.markOut))
        let range = try #require(model.edit.ranges.first)
        #expect(model.edit.ranges.count == 1)
        #expect(range.start == t(1, 2))
        #expect(range.end == t(31, 24))
        #expect(model.selectedRangeID == range.id)
        #expect(model.markIn == nil && model.markOut == nil)

        // O first, then I, also adds a range; an out before the in starts over.
        model.player.seek(toFrame: 44)
        model.perform(.markOut)
        model.player.seek(toFrame: 40)
        model.perform(.markIn)
        #expect(model.edit.ranges.map(\.start) == [t(1, 2), t(5, 3)])
        #expect(model.edit.ranges.last?.end == t(15, 8))
        model.player.seek(toFrame: 5)
        model.perform(.markIn)
        model.player.seek(toFrame: 2)
        model.perform(.markOut)
        #expect(model.markIn == nil && model.markOut == 2)
        model.perform(.clearMarks)
        #expect(model.markOut == nil)
        #expect(model.edit.ranges.count == 2)
    }

    @Test func splitDeleteAndEdgeDragsApplySnapAndNeverOverlap() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.addRange(frames: 0, through: 23)
        model.addRange(frames: 30, through: 40)
        model.player.seek(toFrame: 10)
        #expect(model.canSplitAtPlayhead)
        model.perform(.splitAtPlayhead)
        #expect(model.edit.ranges.map(\.end) == [t(10, 24), t(1, 1), t(41, 24)])
        let right = try #require(model.selectedRangeID)
        #expect(model.edit.ranges[1].id == right)

        model.perform(.deleteRange)
        #expect(model.edit.ranges.count == 2)
        #expect(model.selectedRangeID == nil)

        // Without a selection, Delete removes the range under the playhead.
        model.player.seek(toFrame: 3)
        model.perform(.deleteRange)
        #expect(model.edit.ranges.map(\.start) == [t(30, 24)])

        let id = try #require(model.edit.ranges.first?.id)
        model.beginRangeDrag(.start, ofRange: id)
        model.dragRangeEdge(to: t(1, 1) + t(1, 100))
        #expect(model.edit.ranges[0].start == t(1, 1))
        #expect(model.player.currentFrame == 24)
        model.dragRangeEdge(to: t(41, 24) + t(1, 1))
        #expect(model.edit.ranges[0].start == t(40, 24))
        model.endRangeDrag()
        #expect(model.edit.normalized(in: try #require(model.editBounds)) == model.edit)
        // The whole drag is one undo step.
        model.undoManager.undo()
        #expect(model.edit.ranges[0].start == t(30, 24))
    }

    @Test func undoAndRedoCoverRangesGainsAndFades() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let undo = model.undoManager
        model.addRange(frames: 0, through: 23)
        let id = try #require(model.selectedRangeID)
        #expect(undo.undoActionName == "Add Range")

        // A slider drag is one step.
        model.beginContinuousEdit()
        model.setGain(Decibels(3), ofRange: id)
        model.setGain(Decibels(7.5), ofRange: id)
        model.endContinuousEdit("Change Gain")
        model.setFade(.start, ofRange: id, to: t(1, 10))
        model.setMasterGain(Decibels(12))
        model.setMasterGain(.silence)
        #expect(model.edit.masterGain == .silence)

        undo.undo()
        #expect(model.edit.masterGain == Decibels(12))
        undo.undo()
        #expect(model.edit.masterGain == .unity)
        undo.undo()
        #expect(model.edit.range(id: id)?.fadeIn == nil)
        undo.undo()
        #expect(model.edit.range(id: id)?.gain == .unity)
        undo.undo()
        #expect(model.edit.isEmpty)
        #expect(model.selectedRangeID == nil)
        #expect(!undo.canUndo)

        undo.redo()
        #expect(model.edit.ranges.count == 1)
        undo.redo()
        #expect(model.edit.range(id: id)?.gain == Decibels(7.5))
        #expect(undo.redoActionName == "Change Fade In")
        undo.redo()
        #expect(model.edit.range(id: id)?.fadeIn == t(1, 10))
    }

    @Test func theDefaultFadeFollowsSettingsWithoutAnUndoStep() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        #expect(model.edit.defaultFade == t(1, 50))
        model.addRange(frames: 0, through: 23)
        fixture.editingSettings.defaultFadeMilliseconds = 50
        #expect(model.edit.defaultFade == t(1, 20))
        model.undoManager.undo()
        #expect(model.edit.isEmpty)
        #expect(model.edit.defaultFade == t(1, 20))
        fixture.editingSettings.defaultFadeMilliseconds = 5000
        #expect(fixture.editingSettings.defaultFadeMilliseconds == 1000)
        #expect(EditingSettingsModel(defaults: UserDefaults(suiteName: fixture.suite)!).defaultFadeMilliseconds == 1000)
    }

    @Test func editedPreviewPlaysOnlyKeptRangesAndSourcePlaysTheWholeFile() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.setPreviewMode(.edited)
        #expect(model.previewMode == .source, "Edited needs a range")

        model.addRange(frames: 24, through: 35)
        model.addRange(frames: 6, through: 11)
        model.player.seek(toFrame: 30)
        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        #expect(model.player.player.currentItem?.asset is AVComposition)
        #expect(model.player.lastFrame == 17)
        #expect(model.player.duration == t(3, 4))
        #expect(model.player.currentFrame == 12)
        #expect(model.playheadSourceFrame == 30)
        let composition = try #require(model.player.player.currentItem?.asset as? AVComposition)
        #expect(composition.duration == CMTime(value: 3, timescale: 4))
        #expect(model.player.player.currentItem?.audioMix != nil)
        #expect(!model.gainTap.currentEnvelope.isPassThrough)

        // Gain reaches the tap at once, without rebuilding the composition.
        let item = model.player.player.currentItem
        model.setMasterGain(Decibels(12))
        #expect(model.player.player.currentItem === item)
        #expect(abs(model.gainTap.currentEnvelope.segments[0].gain - Decibels(12).linear) < 1e-9)

        // Scrubbing into a gap lands on the next kept frame.
        model.scrub(toSourceFrame: 15)
        #expect(model.playheadSourceFrame == 24)

        // New range timing rebuilds it.
        model.addRange(frames: 40, through: 47)
        try await #require(fixture.eventually { model.player.lastFrame == 25 })
        #expect(model.playheadSourceFrame == 24)

        model.setPreviewMode(.source)
        #expect(model.activeTimeline == nil)
        #expect(model.player.player.currentItem?.asset is AVURLAsset)
        #expect(model.player.lastFrame == 47)
        #expect(model.player.currentFrame == 24)
        #expect(model.gainTap.currentEnvelope.isPassThrough)
    }

    @Test func pendingBuildUsesTheLatestTransportAndRejectsAnObsoleteLayoutDuringDrag() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        model.buildEditedPreview = gate.build
        model.addRange(frames: 2, through: 40)
        let original = model.player.player.currentItem
        model.player.togglePlayPause()
        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { gate.count == 1 })

        model.player.stop()
        model.seek(toSourceFrame: 26)
        model.beginContinuousEdit()
        model.addRange(frames: 43, through: 45)
        gate.release(1)
        try await #require(fixture.eventually { model.previewTask == nil })
        #expect(model.player.player.currentItem === original)
        #expect(model.activeTimeline == nil)
        #expect(model.gainTap.currentEnvelope.isPassThrough)
        #expect(gate.count == 1)

        model.player.shuttleForward()
        #expect(model.player.rate == 1)
        model.endContinuousEdit("Adjust Ranges")
        try await #require(fixture.eventually { gate.count == 2 })
        model.player.stop()
        model.seek(toSourceFrame: 44)
        gate.release(2)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        #expect(model.activeTimeline?.segments.map(\.sourceStart) == [t(2, 24), t(43, 24)])
        #expect(model.gainTap.currentEnvelope.segments.count == 2)
        #expect(model.playheadSourceFrame == 44)
        #expect(model.player.rate == 0)
    }

    @Test func buildFailureAndPlaybackFailureFallBackAtTheCurrentSourceFrame() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        model.buildEditedPreview = gate.build
        model.addRange(frames: 6, through: 11)
        model.addRange(frames: 24, through: 40)
        model.seek(toSourceFrame: 8)
        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { gate.count == 1 })
        model.seek(toSourceFrame: 28)
        gate.release(1, failing: true)
        try await #require(fixture.eventually { model.editedPreviewError != nil })
        #expect(model.previewMode == .source)
        #expect(model.playheadSourceFrame == 28)
        #expect(model.player.rate == 0)

        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { gate.count == 2 })
        gate.release(2)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        model.seek(toSourceFrame: 35)
        model.addRange(frames: 43, through: 45)
        try await #require(fixture.eventually { gate.count == 3 })
        let task = try #require(model.previewTask)
        let item = try #require(model.player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        #expect(model.previewMode == .source)
        #expect(model.activeTimeline == nil)
        #expect(model.playheadSourceFrame == 35)
        #expect(model.player.rate == 0)
        #expect(model.editedPreviewError != nil)
        gate.release(3)
        await task.value
        #expect(model.activeTimeline == nil)
        #expect(model.playheadSourceFrame == 35)
    }

    @Test func gainControlsClampAndFadeToggleUsesTheSettingsDefault() async throws {
        for floor in [-60.0, -24.0] {
            let mutedPosition = GainControl.sliderPosition(for: .silence, floor: floor)
            #expect(GainControl.sliderGain(at: mutedPosition, floor: floor) == .silence)
            #expect(GainControl.sliderGain(at: floor - 0.5, floor: floor) == Decibels(floor))
            #expect(GainControl.sliderGain(at: 3.24, floor: floor) == Decibels(3))
            #expect(GainControl.sliderGain(at: 3.26, floor: floor) == Decibels(3.5))
            #expect(GainControl.steppedGain(from: .silence, by: -0.5, floor: floor) == .silence)
            #expect(GainControl.steppedGain(from: .silence, by: 0.5, floor: floor) == Decibels(floor))
            #expect(GainControl.steppedGain(from: Decibels(floor), by: -0.5, floor: floor) == .silence)
            #expect(GainControl.steppedGain(from: .maximum, by: 0.5, floor: floor) == .maximum)
        }

        let fixture = try await openFixture()
        let model = fixture.model
        model.addRange(frames: 0, through: 30)
        let id = try #require(model.selectedRangeID)
        fixture.editingSettings.defaultFadeMilliseconds = 50
        model.setFade(.start, ofRange: id, to: FadeControl.customLength(enabled: true, defaultFade: model.edit.defaultFade))
        #expect(model.edit.range(id: id)?.fadeIn == t(1, 20))
        fixture.editingSettings.defaultFadeMilliseconds = 100
        #expect(model.edit.range(id: id)?.fadeIn == t(1, 20))
        model.setFade(.start, ofRange: id, to: FadeControl.customLength(enabled: false, defaultFade: model.edit.defaultFade))
        let range = try #require(model.edit.range(id: id))
        #expect(range.fadeIn == nil)
        #expect(model.edit.effectiveFadeIn(of: range) == t(1, 10))
    }

    @Test func deletingTheLastRangeReturnsToSource() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.addRange(frames: 0, through: 11)
        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        model.deleteRange(id: try #require(model.edit.ranges.first?.id))
        #expect(model.previewMode == .source)
        #expect(model.activeTimeline == nil)
        #expect(model.player.lastFrame == 47)
        // Undo brings the range back; the preview stays on Source until chosen again.
        model.undoManager.undo()
        #expect(model.edit.ranges.count == 1)
        #expect(model.previewMode == .source)
    }

    @Test func openingAnotherSourceStartsAFreshEdit() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.addRange(frames: 0, through: 11)
        model.player.seek(toFrame: 20)
        model.perform(.markIn)
        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        model.open(try fixture.file("other.mp4"))
        try await #require(fixture.eventually { model.isReady && model.media?.source.lastPathComponent == "other.mp4" })
        #expect(model.edit.isEmpty)
        #expect(model.markIn == nil)
        #expect(model.previewMode == .source)
        #expect(model.activeTimeline == nil)
        #expect(!model.undoManager.canUndo)
    }

    @Test func usesTheWindowUndoManagerOnceAttached() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let window = UndoManager()
        model.addRange(frames: 0, through: 11)
        model.attach(undoManager: window)
        #expect(!window.canUndo)
        model.addRange(frames: 20, through: 30)
        #expect(window.canUndo)
        window.undo()
        #expect(model.edit.ranges.count == 1)
    }
}

@MainActor
private final class PreviewBuildGate {
    private(set) var count = 0
    private var waiting: [Int: CheckedContinuation<Void, any Error>] = [:]

    func build(_ builder: EditedPreviewBuilder, _ timeline: EditedTimeline) async throws -> EditedPreviewBuilder.Preview {
        count += 1
        try await withCheckedThrowingContinuation { waiting[count] = $0 }
        return try await builder.makePreview(for: timeline)
    }

    func release(_ index: Int, failing: Bool = false) {
        guard let continuation = waiting.removeValue(forKey: index) else { return }
        if failing {
            continuation.resume(throwing: CocoaError(.fileReadCorruptFile))
        } else {
            continuation.resume()
        }
    }
}

@Suite struct EditingKeyTests {
    @Test func mapsTheEditingKeys() throws {
        func command(_ key: KeyEquivalent, _ characters: String, _ modifiers: EventModifiers = []) -> TransportCommand? {
            TransportCommand.command(key: key, characters: characters, modifiers: modifiers)
        }
        #expect(command("i", "i") == .markIn)
        #expect(command("o", "O", .shift) == .markOut)
        #expect(command(.escape, "\u{1B}") == .clearMarks)
        #expect(command(.delete, "\u{7F}") == .deleteRange)
        #expect(command(.deleteForward, "") == .deleteRange)
        #expect(command("i", "i", .command) == nil)

        func event(_ characters: String, keyCode: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
            ))
        }
        #expect(TransportCommand.command(for: try event("\u{7F}", keyCode: 51)) == .deleteRange)
        #expect(TransportCommand.command(for: try event("\u{1B}", keyCode: 53)) == .clearMarks)
        #expect(TransportCommand.command(for: try event("o", keyCode: 31)) == .markOut)
    }
}

@MainActor
@Suite struct TimelineRangeLaneTests {
    private func canvas() -> TimelineCanvas {
        let canvas = TimelineCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 174))
        canvas.pointsPerSecond = 100
        canvas.editState = TimelineEditState(ranges: [
            EditorModel.Span(KeepRange(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, start: t(1, 2), end: t(1, 1))),
            EditorModel.Span(KeepRange(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, start: t(1, 1), end: t(3, 2))),
        ])
        return canvas
    }

    @Test func grabsTheNearestEdgeOrSelectsARange() {
        let canvas = canvas()
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let laneY = TimelineCanvas.Layout.rangeTop + 4
        #expect(canvas.rangeHit(at: NSPoint(x: 52, y: laneY)) == .edge(first, .start))
        #expect(canvas.rangeHit(at: NSPoint(x: 75, y: laneY)) == .range(first))
        // On the shared boundary at 100 points, the side the pointer is on wins.
        #expect(canvas.rangeHit(at: NSPoint(x: 98, y: laneY)) == .edge(first, .end))
        #expect(canvas.rangeHit(at: NSPoint(x: 102, y: laneY)) == .edge(second, .start))
        #expect(canvas.rangeHit(at: NSPoint(x: 300, y: laneY)) == nil)
        // Outside the lane the timeline scrubs.
        #expect(canvas.rangeHit(at: NSPoint(x: 75, y: 5)) == nil)
    }

    @Test func clickKeepsTheEdgeAndAnOffCentreDragUsesThePointerDelta() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        editor.open(try fixture.file("trim.mov"))
        try await #require(fixture.eventually { editor.isReady })
        editor.addRange(frames: 12, through: 23)
        let canvas = canvas()
        canvas.pointsPerSecond = 96
        canvas.content = editor.timelineContent
        canvas.editState.ranges = EditorModel.layout(of: editor.edit)
        canvas.onSelectRange = { editor.selectRange($0) }
        canvas.onRangeDrag = { event in
            switch event {
            case let .began(id, edge): editor.beginRangeDrag(edge, ofRange: id)
            case let .moved(time): editor.dragRangeEdge(to: time)
            case .ended: editor.endRangeDrag()
            }
        }
        let window = NSWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = canvas
        func event(_ type: NSEvent.EventType, at x: CGFloat) throws -> NSEvent {
            let point = canvas.convert(NSPoint(x: x, y: TimelineCanvas.Layout.rangeTop + 3), to: nil)
            return try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 0
            ))
        }

        canvas.mouseDown(with: try event(.leftMouseDown, at: 51))
        canvas.mouseUp(with: try event(.leftMouseUp, at: 51))
        #expect(editor.edit.ranges.first?.start == t(12, 24))
        #expect(editor.undoManager.undoActionName == "Add Range")

        canvas.mouseDown(with: try event(.leftMouseDown, at: 51))
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: 63))
        canvas.mouseUp(with: try event(.leftMouseUp, at: 63))
        #expect(editor.edit.ranges.first?.start == t(15, 24))
        #expect(editor.undoManager.undoActionName == "Adjust Range")
        editor.undoManager.undo()
        #expect(editor.edit.ranges.first?.start == t(12, 24))
    }

    @Test func outMarkUsesThePartialLastAudioFrameBoundary() throws {
        let media = try EditorFixtureMedia.make(duration: "1.99")
        let content = TimelineContent(media: media, lastFrame: media.frameGrid.lastFrame(duration: media.duration))
        #expect(content.grid.time(ofFrame: content.lastFrame + 1) == t(2, 1))
        #expect(content.editBounds.boundary(ofFrame: content.lastFrame + 1) == t(199, 100))
        #expect(content.duration == 1.99)
    }

    @Test func drawsRangesAndMarks() throws {
        let fixtureMedia = try EditorFixtureMedia.make()
        let canvas = canvas()
        canvas.content = TimelineContent(media: fixtureMedia, lastFrame: 47)
        canvas.editState.selectedRangeID = canvas.editState.ranges.first?.id
        canvas.editState.markIn = 3
        let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        // The dimmed area before the first range is darker than the kept area.
        let scale = CGFloat(bitmap.pixelsWide) / canvas.bounds.width
        func brightness(x: CGFloat, y: CGFloat) throws -> CGFloat {
            let color = bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB)
            return try #require(color).brightnessComponent
        }
        let y = TimelineCanvas.Layout.filmstripTop + 70
        let dimmed = try brightness(x: 20, y: y)
        let kept = try brightness(x: 75, y: y)
        #expect(dimmed < kept)
    }
}

/// Media shaped like the editor fixture's, for drawing tests.
private enum EditorFixtureMedia {
    static func make(duration: String = "2.000000") throws -> IngestedMedia {
        let probe = MediaProbe(
            streams: [
                MediaProbe.Stream(index: 0, codecType: "audio", codecName: "aac", sampleRate: "48000", channels: 2),
            ],
            format: MediaProbe.Format(formatName: "mov,mp4,m4a,3gp,3g2,mj2", duration: duration)
        )
        let record = IngestRecord(
            fingerprint: SourceFingerprint(path: "/tmp/x.m4a", size: 1, modifiedSeconds: 0, modifiedNanoseconds: 0),
            info: MediaInfo(probe: probe), plan: .direct, keyframes: .empty
        )
        return IngestedMedia(
            source: URL(filePath: "/tmp/x.m4a"), previewURL: URL(filePath: "/tmp/x.m4a"), record: record,
            cache: MediaCacheEntry(directory: URL(filePath: "/tmp/vidclipx-none"))
        )
    }
}

/// The Edited preview playing in a real AVPlayer from a synthetic source: the gain tap runs
/// in real time and drives the level meter.
@MainActor
@Suite(.enabled(if: AppMediaTools.paths != nil, "Managed ffmpeg/ffprobe are not installed"))
struct EditedPlaybackTests {
    @Test func sourceAndEditedPlayAndMeterTheSameDefaultAudioTrack() async throws {
        let tools = try #require(AppMediaTools.paths)
        let fixture = try EditorFixture()
        let source = fixture.root.appending(path: "alternate-audio.mov")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error",
            "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono",
            "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000",
            "-t", "5", "-map", "0:v", "-map", "1:a", "-map", "2:a",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le",
            "-disposition:a:0", "0", "-disposition:a:1", "default", source.path,
        ]), timeout: .seconds(30))
        let ingestor = MediaIngestor(
            ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, cache: MediaCache(root: fixture.root.appending(path: "cache"))
        )
        let model = EditorModel(
            recents: fixture.recents, editingSettings: fixture.editingSettings, loadWaveform: { _ in nil },
            makeIngest: { { url, progress in try await ingestor.ingest(url, progress: progress) } }
        )
        defer { model.close() }
        model.player.player.volume = 0.05
        model.open(source)
        try await #require(fixture.eventually { fixture.recents.urls.count == 1 })
        let item = try #require(model.player.player.currentItem)
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        try #require(tracks.count == 2)
        #expect(item.audioMix?.inputParameters.first?.trackID == tracks[1].trackID)
        #expect(item.tracks.filter { $0.assetTrack?.mediaType == .audio && $0.isEnabled }.map {
            $0.assetTrack?.trackID
        } == [tracks[1].trackID])
        model.addRange(frames: 1, through: 110)
        model.seek(toSourceFrame: 50)
        model.player.shuttleForward()
        try await #require(fixture.eventually { model.gainTap.meter.reading().left > 0.05 })

        model.player.shuttleForward()
        #expect(model.player.rate == 2)
        model.gainTap.meter.reset()
        model.setPreviewMode(.edited)
        try await #require(fixture.eventually { model.activeTimeline != nil && model.player.player.rate == 2 })
        try await #require(fixture.eventually { model.gainTap.meter.reading().left > 0.05 })
        model.player.stop()

        model.seek(toSourceFrame: 70)
        try #require(model.player.player.currentItem?.canPlayReverse == true)
        model.player.shuttleReverse()
        #expect(model.player.rate == -1)
        model.setPreviewMode(.source)
        try await #require(fixture.eventually { model.player.player.currentItem?.status == .readyToPlay })
        try #require(model.player.player.currentItem?.canPlayReverse == true)
        try await #require(fixture.eventually { model.player.player.rate == -1 })
    }

    @Test func editedPlaybackMetersBoostedOutput() async throws {
        let tools = try #require(AppMediaTools.paths)
        let root = FileManager.default.temporaryDirectory.appending(path: "vidclipx-edited-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "clip.mp4")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "3",
            "-c:v", "libx264", "-g", "12", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", source.path,
        ]), timeout: .seconds(60))
        let ingestor = MediaIngestor(ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, cache: MediaCache(root: root.appending(path: "cache")))
        let suite = "VidClipXTests.edited.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = EditorModel(
            recents: RecentFilesModel(defaults: UserDefaults(suiteName: suite)!),
            editingSettings: EditingSettingsModel(defaults: UserDefaults(suiteName: suite)!),
            loadWaveform: { _ in nil },
            makeIngest: { { url, progress in try await ingestor.ingest(url, progress: progress) } }
        )
        model.open(source)
        let deadline = ContinuousClock.now + .seconds(20)
        while !model.isReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.isReady)
        model.addRange(frames: 0, through: 23)
        model.addRange(frames: 48, through: 71)
        model.setMasterGain(Decibels(12))
        model.player.player.volume = 0.05
        model.setPreviewMode(.edited)
        while model.activeTimeline == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.activeTimeline != nil)
        model.player.togglePlayPause()
        var loudest: Float = 0
        while ContinuousClock.now < deadline, model.player.currentFrame < 30 {
            loudest = max(loudest, model.gainTap.meter.reading().left)
            try await Task.sleep(for: .milliseconds(20))
        }
        model.player.stop()
        #expect(model.player.currentFrame >= 30, "Edited playback reached the second range")
        // The sine is about −18 dBFS; +12 dB lifts it to about −6 dBFS.
        #expect(loudest > 0.4, "Metered peak \(loudest)")
        model.close()
    }
}
