@preconcurrency import AVFoundation
import AppKit
import Foundation
import SwiftUI
import Testing
import VidClipXCore
@testable import VidClipX

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

/// Cutting, undo and the edited-clip player in `EditorModel` (spec §4.4–4.6). The fake source
/// is 2 s at 24 fps (frames 0…47) with a silent WAV preview.
@MainActor
@Suite struct EditingTests {
    /// Opens the fixture and waits for the edited clip (one section covering the source) to load.
    private func openFixture(startsEmpty: Bool = false) async throws -> EditorFixture {
        let fixture = try EditorFixture(startsEmpty: startsEmpty)
        fixture.model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { fixture.model.isReady })
        if !startsEmpty { try await #require(fixture.eventually { fixture.model.activeTimeline != nil }) }
        return fixture
    }

    @Test func aNewSourceOpensAsOneSectionAndPlaysTheEditedClip() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        #expect(model.edit.ranges.map(\.start) == [.zero])
        #expect(model.edit.ranges.map(\.end) == [t(2, 1)])
        #expect(model.edit.defaultFade == t(1, 50))
        #expect(!model.undoManager.canUndo)
        #expect(!model.blocksDownloadAutoOpen)
        #expect(model.player.player.currentItem?.asset is AVComposition)
        #expect(model.player.player.currentItem?.audioMix != nil)
        #expect(model.player.lastFrame == 47)
        #expect(model.layout?.frameCount == 48)
        #expect(model.selectedRangeIDs.isEmpty)
        try await #require(fixture.eventually { fixture.recents.urls.count == 1 })
    }

    @Test func scissorsSplitsAtThePlayheadAndSelectsTheRightPart() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let item = model.player.player.currentItem
        model.seek(toEditedFrame: 12)
        #expect(model.playheadFrame == 12)
        #expect(model.canSplitAtPlayhead)
        #expect(model.perform(.splitAtPlayhead))
        #expect(model.edit.ranges.map(\.end) == [t(1, 2), t(2, 1)])
        #expect(model.selectedRangeID == model.edit.ranges[1].id)
        #expect(model.undoManager.undoActionName == "Split Section")
        // The same frames play: the composition stays, with a fade at the new cut.
        #expect(model.player.player.currentItem === item)
        #expect(model.activeTimeline?.segments.count == 2)
        #expect(model.gainTap.currentEnvelope.segments.count == 2)
        // On a cut, or at the start, there is nothing to split.
        #expect(!model.canSplitAtPlayhead)
        model.seek(toEditedFrame: 0)
        #expect(!model.canSplitAtPlayhead)

        model.undoManager.undo()
        #expect(model.edit.ranges.count == 1)
        #expect(model.selectedRangeID == nil)
        #expect(model.player.player.currentItem === item)
        #expect(model.activeTimeline?.segments.count == 1)
    }

    @Test func deleteClosesUpTheTimelineAndPlaysOnlyWhatIsLeft() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.seek(toEditedFrame: 12)
        model.splitAtPlayhead()
        model.seek(toEditedFrame: 36)
        model.splitAtPlayhead()
        let middle = model.edit.ranges[1].id
        model.selectRange(middle)
        model.seek(toEditedFrame: 20)
        #expect(model.canDeleteRange)
        model.perform(.deleteRange)
        #expect(model.edit.ranges.map(\.start) == [.zero, t(3, 2)])
        #expect(model.selectedRangeIDs.isEmpty)
        #expect(model.undoManager.undoActionName == "Delete Section")
        #expect(model.layout?.frameCount == 24)
        // The playhead was in the deleted section: it moves to the start of the next one.
        #expect(model.playheadFrame == 12)
        try await #require(fixture.eventually { model.player.lastFrame == 23 })
        #expect(model.player.duration == t(1, 1))
        #expect(model.playheadFrame == 12)
        #expect(model.playheadSourceFrame == 36)

        // Steps and Home/End move through the edited clip only.
        model.perform(.stepFrames(-1))
        #expect(model.playheadSourceFrame == 11)
        model.perform(.goToEnd)
        #expect(model.playheadFrame == 23)
        #expect(model.playheadSourceFrame == 47)
        model.perform(.goToStart)
        #expect(model.playheadSourceFrame == 0)

        // Without a selection, Delete removes the section under the playhead.
        model.perform(.deleteRange)
        #expect(model.edit.ranges.map(\.start) == [t(3, 2)])
        try await #require(fixture.eventually { model.player.lastFrame == 11 })
        #expect(model.playheadSourceFrame == 36)

        model.undoManager.undo()
        model.undoManager.undo()
        #expect(model.edit.ranges.count == 3)
        try await #require(fixture.eventually { model.player.lastFrame == 47 })
    }

    @Test func iAndOCutAtBothPointsAndSelectTheSectionBetweenAsOneStep() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.seek(toEditedFrame: 12)
        #expect(model.perform(.markIn))
        #expect(model.markIn == 12)
        #expect(model.edit.ranges.count == 1)
        model.seek(toEditedFrame: 23)
        #expect(model.perform(.markOut))
        #expect(model.edit.ranges.map(\.start) == [.zero, t(1, 2), t(1, 1)])
        let marked = model.edit.ranges[1].id
        #expect(model.selectedRangeIDs == [marked])
        #expect(model.markIn == nil && model.markOut == nil)
        #expect(model.undoManager.undoActionName == "Mark Section")
        model.perform(.deleteRange)
        #expect(model.edit.ranges.count == 2)
        model.undoManager.undo()
        model.undoManager.undo()
        #expect(model.edit.ranges.count == 1)

        // O first, then I, also marks; an out before the in starts over.
        model.seek(toEditedFrame: 40)
        model.perform(.markOut)
        model.seek(toEditedFrame: 30)
        model.perform(.markIn)
        #expect(model.edit.ranges.map(\.start) == [.zero, t(5, 4), t(41, 24)])
        model.seek(toEditedFrame: 5)
        model.perform(.markIn)
        model.seek(toEditedFrame: 2)
        model.perform(.markOut)
        #expect(model.markIn == nil && model.markOut == 2)
        model.perform(.clearMarks)
        #expect(model.markOut == nil)

        // Marks across a cut select every section between them.
        model.perform(.deleteRange)
        #expect(model.edit.ranges.map(\.start) == [.zero, t(41, 24)])
        model.seek(toEditedFrame: 25)
        model.perform(.markIn)
        model.seek(toEditedFrame: 32)
        #expect(model.playheadSourceFrame == 43)
        model.perform(.markOut)
        #expect(model.edit.ranges.map(\.start) == [.zero, t(25, 24), t(41, 24), t(11, 6)])
        #expect(model.selectedRangeIDs == [model.edit.ranges[1].id, model.edit.ranges[2].id])
        #expect(model.selectedRangeID == model.edit.ranges[1].id)
        #expect(model.selectedRange == nil)
        model.perform(.deleteRange)
        #expect(model.undoManager.undoActionName == "Delete Sections")
        #expect(model.edit.ranges.map(\.start) == [.zero, t(11, 6)])
    }

    @Test func edgeDragsTrimInwardAndRecoverDeletedFramesOutward() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let bounds = try #require(model.editBounds)
        model.seek(toEditedFrame: 12)
        model.perform(.markIn)
        model.seek(toEditedFrame: 23)
        model.perform(.markOut)
        model.perform(.deleteRange)
        let first = model.edit.ranges[0].id
        let second = model.edit.ranges[1].id
        try await #require(fixture.eventually { model.player.lastFrame == 35 })

        // While trimming, the player shows the source frame at the edge.
        model.beginRangeDrag(.end, ofRange: first)
        #expect(model.activeTimeline == nil)
        #expect(model.player.currentFrame == 11)
        model.dragRangeEdge(by: t(1, 1))
        #expect(model.edit.range(id: first)?.end == t(1, 1), "Outward stops at the next section")
        #expect(model.player.currentFrame == 23)
        #expect(model.layout?.frameCount == 48)
        model.dragRangeEdge(by: t(-2, 24))
        #expect(model.edit.range(id: first)?.end == t(10, 24))
        #expect(model.player.currentFrame == 9)
        model.endRangeDrag()
        #expect(model.undoManager.undoActionName == "Adjust Section")
        try await #require(fixture.eventually { model.activeTimeline?.frameCount == 34 })
        #expect(model.playheadSourceFrame == 9)
        #expect(model.playheadFrame == 9)
        // The whole drag is one undo step.
        model.undoManager.undo()
        #expect(model.edit.range(id: first)?.end == t(1, 2))

        model.beginRangeDrag(.start, ofRange: second)
        model.dragRangeEdge(by: t(-5, 1))
        #expect(model.edit.range(id: second)?.start == t(1, 2))
        model.dragRangeEdge(by: t(1, 24))
        #expect(model.edit.range(id: second)?.start == t(25, 24))
        model.endRangeDrag()
        #expect(model.edit.normalized(in: bounds) == model.edit)
        try await #require(fixture.eventually { model.activeTimeline?.frameCount == 35 })
    }

    @Test func gainReachesThePlayerWithoutRebuildingTheClip() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let item = model.player.player.currentItem
        #expect(!model.gainTap.currentEnvelope.isPassThrough)
        model.setMasterGain(Decibels(12))
        #expect(model.player.player.currentItem === item)
        #expect(abs(model.gainTap.currentEnvelope.segments[0].gain - Decibels(12).linear) < 1e-9)
    }

    @Test func deletingEverySectionEmptiesThePlayerUntilUndo() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.seek(toEditedFrame: 30)
        model.perform(.deleteRange)
        #expect(model.edit.isEmpty)
        #expect(!model.player.isLoaded)
        #expect(model.activeTimeline == nil)
        #expect(model.layout?.isEmpty == true)
        #expect(!model.canDeleteRange)
        #expect(!model.canSplitAtPlayhead)
        model.perform(.markIn)
        #expect(model.markIn == nil)
        model.perform(.togglePlayback)
        #expect(!model.player.isPlaying)

        model.undoManager.undo()
        #expect(model.edit.ranges.count == 1)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        #expect(model.player.lastFrame == 47)
        #expect(model.playheadSourceFrame == 30)
    }

    @Test func undoAndRedoCoverSectionsGainsAndFades() async throws {
        let fixture = try await openFixture(startsEmpty: true)
        let model = fixture.model
        let undo = model.undoManager
        model.addRange(frames: 0, through: 23)
        let id = try #require(model.selectedRangeID)
        #expect(undo.undoActionName == "Add Section")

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
        let fixture = try await openFixture(startsEmpty: true)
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

    @Test func firstBuildUsesTheLatestSectionsGainAndPlayhead() async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        defer { gate.releaseAll() }
        model.buildEditedPreview = gate.build
        model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { model.canUseTransport && gate.count == 1 })
        let original = try #require(model.player.player.currentItem)
        #expect(original.asset is AVURLAsset)

        model.seek(toSourceFrame: 26)
        model.splitAtPlayhead()
        model.setMasterGain(Decibels(3))
        model.seek(toSourceFrame: 44)
        #expect(model.player.player.currentItem === original)
        gate.release(1)
        try await #require(fixture.eventually { model.activeTimeline != nil })
        #expect(gate.count == 1)
        #expect(model.activeTimeline?.segments.map(\.sourceStart) == [.zero, t(26, 24)])
        let envelope = model.gainTap.currentEnvelope
        #expect(envelope.segments.count == 2)
        #expect(envelope.segments.first?.gain == Decibels(3).linear)
        #expect(model.playheadSourceFrame == 44)
    }

    @Test(arguments: [false, true])
    func deletingTheLastSectionCancelsAPendingBuild(afterFirstBuild: Bool) async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        defer { gate.releaseAll() }
        let file = try fixture.file("clip.mp4")
        if afterFirstBuild {
            model.open(file)
            try await #require(fixture.eventually { model.activeTimeline != nil })
        }
        model.buildEditedPreview = gate.build
        if afterFirstBuild {
            model.seek(toEditedFrame: 24)
            model.splitAtPlayhead()
            model.deleteSelectedRange()
        } else {
            model.open(file)
        }
        try await #require(fixture.eventually { gate.count == 1 })
        let build = try #require(model.previewTask)
        model.seek(toEditedFrame: 10)
        model.perform(.togglePlayback)
        #expect(model.player.isPlaying == !afterFirstBuild)

        model.perform(.deleteRange)
        #expect(model.edit.isEmpty)
        #expect(model.previewTask == nil)
        #expect(model.player.player.currentItem == nil)
        #expect(!model.player.isPlaying)
        gate.release(1)
        await build.value
        #expect(model.activeTimeline == nil)
        #expect(model.player.player.currentItem == nil)
        #expect(gate.count == 1)
    }

    @Test func startingAnEdgeTrimCancelsTheInFlightBuild() async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        defer { gate.releaseAll() }
        model.buildEditedPreview = gate.build
        model.open(try fixture.file("trim.mov"))
        try await #require(fixture.eventually { gate.count == 1 })
        let obsolete = try #require(model.previewTask)
        let id = try #require(model.edit.ranges.first?.id)
        model.beginRangeDrag(.end, ofRange: id)
        model.dragRangeEdge(by: t(-3, 24))
        let trimItem = try #require(model.player.player.currentItem)

        gate.release(1)
        await obsolete.value
        #expect(model.activeTimeline == nil)
        #expect(model.player.player.currentItem === trimItem)
        #expect(model.playheadSourceFrame == 44)
        #expect(!model.canUseTransport)

        model.endRangeDrag()
        try await #require(fixture.eventually { gate.count == 2 })
        gate.release(2)
        try await #require(fixture.eventually { model.canUseTransport })
        #expect(model.player.lastFrame == 44)
        #expect(model.playheadSourceFrame == 44)
    }

    @Test(arguments: [false, true])
    func rebuildBlocksStaleTransportAndResumesOnTheCurrentCut(duringFirstBuild: Bool) async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        defer { gate.releaseAll() }
        let file = try fixture.file("clip.mp4")
        if !duringFirstBuild {
            model.open(file)
            try await #require(fixture.eventually { model.activeTimeline != nil })
        }
        model.buildEditedPreview = gate.build
        if duringFirstBuild {
            model.open(file)
            try await #require(fixture.eventually { gate.count == 1 })
        }
        model.seek(toEditedFrame: 24)
        model.splitAtPlayhead()
        model.seek(toEditedFrame: 12)
        model.perform(.shuttleForward)
        #expect(model.player.rate == 1)
        model.deleteSelectedRange()

        #expect(model.player.player.currentItem == nil)
        #expect(!model.canUseTransport)
        try await #require(fixture.eventually { gate.count == 1 })
        let frame = model.playheadSourceFrame
        exerciseUnavailableTransport(model)
        #expect(model.playheadSourceFrame == frame)
        #expect(model.player.player.currentItem == nil)

        model.scrub(toEditedFrame: 6)
        #expect(model.playheadSourceFrame == 6)
        gate.release(1)
        if duringFirstBuild {
            try await #require(fixture.eventually { gate.count == 2 })
            #expect(model.player.player.currentItem == nil)
            #expect(model.playheadSourceFrame == 6)
            gate.release(2)
        }
        try await #require(fixture.eventually { model.canUseTransport })
        #expect(model.player.lastFrame == 23)
        #expect(model.player.rate == 1)
        model.perform(.goToEnd)
        #expect(model.playheadSourceFrame == 23)
    }

    @Test func gappedPreviewFailureParksOnAKeptFrameAndCanRetryWithoutEditing() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let gate = PreviewBuildGate()
        defer { gate.releaseAll() }
        model.buildEditedPreview = gate.build
        model.seek(toEditedFrame: 12)
        model.markInAtPlayhead()
        model.seek(toEditedFrame: 23)
        model.markOutAtPlayhead()
        model.seek(toSourceFrame: 20)
        model.deleteSelectedRange()
        let edit = model.edit
        try await #require(fixture.eventually { gate.count == 1 })
        gate.release(1, failing: true)
        try await #require(fixture.eventually { model.editedPreviewError != nil })

        #expect(model.activeTimeline == nil)
        let still = try #require(model.player.player.currentItem)
        #expect(still.asset is AVURLAsset)
        #expect(model.playheadSourceFrame == 24)
        #expect(!model.canUseTransport)
        exerciseUnavailableTransport(model)
        #expect(model.player.player.currentItem === still)
        #expect(model.player.currentFrame == 24)
        #expect(model.playheadSourceFrame == 24)

        model.retryEditedPreview()
        try await #require(fixture.eventually { gate.count == 2 })
        gate.release(2)
        try await #require(fixture.eventually { model.canUseTransport })
        #expect(model.editedPreviewError == nil)
        #expect(model.edit == edit)
        #expect(model.playheadSourceFrame == 24)
        model.perform(.goToStart)
        #expect(model.playheadSourceFrame == 0)

        model.seek(toSourceFrame: 35)
        let item = try #require(model.player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        #expect(model.activeTimeline == nil)
        #expect(model.playheadSourceFrame == 35)
        #expect(model.player.rate == 0)
        #expect(model.editedPreviewError != nil)

        model.selectedRangeIDs = Set(edit.ranges.map(\.id))
        model.perform(.deleteRange)
        #expect(model.edit.isEmpty)
        #expect(model.editedPreviewError == nil)
        #expect(model.player.player.currentItem == nil)
    }

    private func exerciseUnavailableTransport(_ model: EditorModel) {
        for command: TransportCommand in [
            .goToStart, .goToEnd, .stepFrames(-1), .stepFrames(1), .stepSeconds(1),
            .togglePlayback, .shuttleForward, .shuttleReverse,
        ] {
            #expect(model.perform(command))
            #expect(model.player.rate == 0)
        }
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

        let fixture = try await openFixture(startsEmpty: true)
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

    @Test func openingAnotherSourceStartsAFreshWholeSection() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        model.seek(toEditedFrame: 12)
        model.splitAtPlayhead()
        model.seek(toEditedFrame: 20)
        model.perform(.markIn)
        model.open(try fixture.file("other.mp4"))
        try await #require(fixture.eventually { model.isReady && model.media?.source.lastPathComponent == "other.mp4" })
        #expect(model.edit.ranges.count == 1)
        #expect(model.edit.ranges.first?.end == t(2, 1))
        #expect(model.markIn == nil)
        #expect(model.selectedRangeIDs.isEmpty)
        #expect(!model.undoManager.canUndo)
        try await #require(fixture.eventually { model.activeTimeline?.segments.count == 1 })
    }

    @Test func usesTheWindowUndoManagerOnceAttached() async throws {
        let fixture = try await openFixture()
        let model = fixture.model
        let window = UndoManager()
        model.seek(toEditedFrame: 12)
        model.splitAtPlayhead()
        model.attach(undoManager: window)
        #expect(!window.canUndo)
        model.seek(toEditedFrame: 30)
        model.splitAtPlayhead()
        #expect(window.canUndo)
        window.undo()
        #expect(model.edit.ranges.count == 2)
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

    func releaseAll() {
        for index in Array(waiting.keys) { release(index) }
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
    private static let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    /// Source 0.5…1 s and 1.5…2 s kept: on the timeline they sit end to end, 0…0.5 and 0.5…1 s.
    private func canvas() -> TimelineCanvas {
        let canvas = TimelineCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 174))
        canvas.pointsPerSecond = 100
        let bounds = EditBounds(grid: FrameGrid(rate: FrameRate(numerator: 24, denominator: 1)!, frameCount: 48), duration: t(2, 1))
        let edit = EditModel(ranges: [
            KeepRange(id: Self.first, start: t(1, 2), end: t(1, 1)), KeepRange(id: Self.second, start: t(3, 2), end: t(2, 1)),
        ])
        canvas.editState = TimelineEditState(layout: EditedLayout(edit: edit, bounds: bounds))
        return canvas
    }

    @Test func grabsTheNearestEdgeOrSelectsASection() {
        let canvas = canvas()
        let laneY = TimelineCanvas.Layout.rangeTop + 4
        #expect(canvas.rangeHit(at: NSPoint(x: 2, y: laneY)) == .edge(Self.first, .start))
        #expect(canvas.rangeHit(at: NSPoint(x: 25, y: laneY)) == .section(Self.first))
        // On the cut at 50 points, the side the pointer is on wins.
        #expect(canvas.rangeHit(at: NSPoint(x: 48, y: laneY)) == .edge(Self.first, .end))
        #expect(canvas.rangeHit(at: NSPoint(x: 52, y: laneY)) == .edge(Self.second, .start))
        #expect(canvas.rangeHit(at: NSPoint(x: 75, y: laneY)) == .section(Self.second))
        #expect(canvas.rangeHit(at: NSPoint(x: 300, y: laneY)) == nil)
        // Outside the lane there are no edges to grab.
        #expect(canvas.rangeHit(at: NSPoint(x: 2, y: 5)) == nil)
    }

    @Test func clickingSelectsASectionAndDraggingAnEdgeTrimsByThePointerDelta() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        editor.open(try fixture.file("trim.mov"))
        try await #require(fixture.eventually { editor.activeTimeline != nil })
        editor.seek(toEditedFrame: 24)
        editor.splitAtPlayhead()
        let (first, second) = (editor.edit.ranges[0].id, editor.edit.ranges[1].id)
        editor.selectRange(nil)
        let canvas = canvas()
        canvas.pointsPerSecond = 96
        canvas.content = editor.timelineContent
        canvas.editState = TimelineEditState(layout: editor.layout)
        canvas.onSelectRange = { editor.selectRange($0) }
        canvas.onScrub = { scrub in
            if case let .moved(frame) = scrub { editor.scrub(toEditedFrame: frame) }
        }
        canvas.onRangeDrag = { event in
            switch event {
            case let .began(id, edge): editor.beginRangeDrag(edge, ofRange: id)
            case let .moved(delta): editor.dragRangeEdge(by: delta)
            case .ended: editor.endRangeDrag()
            }
        }
        let window = NSWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = canvas
        func event(_ type: NSEvent.EventType, at x: CGFloat, y: CGFloat = TimelineCanvas.Layout.rangeTop + 3) throws -> NSEvent {
            let point = canvas.convert(NSPoint(x: x, y: y), to: nil)
            return try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 0
            ))
        }

        // A click in the filmstrip selects the section under it and moves the playhead there.
        let filmstripY = TimelineCanvas.Layout.filmstripTop + 10
        canvas.mouseDown(with: try event(.leftMouseDown, at: 150, y: filmstripY))
        canvas.mouseUp(with: try event(.leftMouseUp, at: 150, y: filmstripY))
        #expect(editor.selectedRangeID == second)
        #expect(editor.playheadFrame == 37)

        // A click on an edge keeps it; dragging it moves it by the pointer's movement.
        canvas.mouseDown(with: try event(.leftMouseDown, at: 95))
        canvas.mouseUp(with: try event(.leftMouseUp, at: 95))
        #expect(editor.selectedRangeID == first)
        #expect(editor.edit.ranges.first?.end == t(1, 1))
        #expect(editor.undoManager.undoActionName == "Split Section")

        canvas.mouseDown(with: try event(.leftMouseDown, at: 95))
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: 83))
        canvas.mouseUp(with: try event(.leftMouseUp, at: 83))
        #expect(editor.edit.ranges.first?.end == t(21, 24))
        #expect(editor.undoManager.undoActionName == "Adjust Section")
        editor.undoManager.undo()
        #expect(editor.edit.ranges.first?.end == t(1, 1))
    }

    @Test func outMarkUsesThePartialLastAudioFrameBoundary() throws {
        let media = try EditorFixtureMedia.make(duration: "1.99")
        let content = TimelineContent(media: media, lastFrame: media.frameGrid.lastFrame(duration: media.duration))
        #expect(content.grid.time(ofFrame: content.lastFrame + 1) == t(2, 1))
        #expect(content.editBounds.boundary(ofFrame: content.lastFrame + 1) == t(199, 100))
        #expect(content.duration == 1.99)
    }

    @Test func clickingAFilmstripCutSelectsAndSeeksToTheRightSection() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        editor.open(try fixture.file("cut.mov"))
        try await #require(fixture.eventually { editor.activeTimeline != nil })
        editor.replaceEdit(with: EditModel(ranges: [
            KeepRange(id: Self.first, start: .zero, end: t(2, 24)),
            KeepRange(id: Self.second, start: t(1, 1), end: t(2, 1)),
        ]), actionName: "Set Up Cut")
        try await #require(fixture.eventually { editor.activeTimeline?.frameCount == 26 })

        let canvas = canvas()
        canvas.pointsPerSecond = 96
        canvas.editState = TimelineEditState(layout: editor.layout)
        canvas.onSelectRange = { editor.selectRange($0) }
        canvas.onScrub = {
            if case let .moved(frame) = $0 { editor.scrub(toEditedFrame: frame) }
        }
        let window = NSWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = canvas
        let cut = canvas.convert(NSPoint(x: 8, y: TimelineCanvas.Layout.filmstripTop + 10), to: nil)
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, at: cut, in: window))
        #expect(editor.selectedRangeID == Self.second)
        #expect(editor.playheadSourceFrame == 24)
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, at: cut, in: window))
        #expect(editor.playheadSourceFrame == 24)
    }

    @Test func changingTheViewportBetweenDragAndMouseUpKeepsTheDisplayedTrim() async throws {
        let fixture = try EditorFixture()
        let editor = fixture.model
        editor.open(try fixture.file("zoomed-trim.mov"))
        try await #require(fixture.eventually { editor.activeTimeline != nil })
        editor.seek(toEditedFrame: 24)
        editor.splitAtPlayhead()
        let id = editor.edit.ranges[0].id

        let rect = NSRect(x: 0, y: 0, width: 200, height: 174)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: true)
        let scroll = TimelineScrollView(frame: rect)
        window.contentView = scroll
        let canvas = scroll.canvas
        scroll.configure(content: try #require(editor.timelineContent), thumbnails: nil)
        scroll.update(TimelineEditState(layout: editor.layout))
        scroll.apply(.init(id: 1, action: .zoomIn))
        scroll.apply(.init(id: 2, action: .zoomIn))
        let cutX = canvas.x(of: t(1, 1))
        scroll.contentView.scroll(to: NSPoint(x: cutX - 100, y: 0))
        canvas.onRangeDrag = { [weak scroll] event in
            switch event {
            case let .began(id, edge): editor.beginRangeDrag(edge, ofRange: id)
            case let .moved(delta):
                editor.dragRangeEdge(by: delta)
                scroll?.update(TimelineEditState(layout: editor.layout))
            case .ended: editor.endRangeDrag()
            }
        }

        let start = canvas.convert(NSPoint(x: cutX - 1, y: TimelineCanvas.Layout.rangeTop + 3), to: nil)
        let end = NSPoint(x: start.x - canvas.pointsPerSecond / 8, y: start.y)
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, at: start, in: window))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: end, in: window))
        try #require(editor.edit.range(id: id)?.end == t(21, 24))
        let origin = scroll.contentView.bounds.minX
        scroll.movePlayhead(to: 0, isPlaying: false)
        #expect(scroll.contentView.bounds.minX == origin)
        scroll.contentView.scroll(to: NSPoint(x: origin + 40, y: 0))
        try #require(scroll.contentView.bounds.minX != origin)

        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, at: end, in: window))
        #expect(editor.edit.range(id: id)?.end == t(21, 24))
        #expect(editor.undoManager.undoActionName == "Adjust Section")
    }

    @Test func shortFilmstripTileUsesOnlyItsOwnSectionAndFitsTheCachedImage() async throws {
        let fixture = try EditorFixture()
        let media = try FakeIngest.media(for: fixture.file("filmstrip.mov"), root: fixture.root)
        let canvas = canvas()
        canvas.pointsPerSecond = 96
        let content = TimelineContent(media: media, lastFrame: 47)
        canvas.content = content
        canvas.editState = TimelineEditState(layout: EditedLayout(edit: EditModel(ranges: [
            KeepRange(start: .zero, end: t(2, 24)),
            KeepRange(start: t(1, 1), end: t(25, 24)),
        ]), bounds: content.editBounds))
        let gap = try thumbnail(width: 32, height: 16, color: CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        let kept = try thumbnail(width: 8, height: 32, color: CGColor(red: 1, green: 0, blue: 1, alpha: 1))
        let provider = ThumbnailProvider(media: media) { frame in
            switch frame {
            case 23: gap
            case 24: kept
            default: throw CocoaError(.fileReadNoSuchFile)
            }
        }
        _ = provider.image(forFrame: 23)
        try await #require(fixture.eventually { provider.image(forFrame: 23) != nil })
        canvas.thumbnails = provider

        // This samples the centre of the one-frame tile (x = 8…12).
        func tileColor() throws -> NSColor {
            let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
            canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / canvas.bounds.width
            let y = TimelineCanvas.Layout.filmstripTop + TimelineCanvas.Layout.filmstrip / 2
            return try #require(bitmap.colorAt(x: Int(10 * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB))
        }
        let pending = try tileColor()
        #expect(pending.greenComponent - pending.redComponent < 0.3)
        try await #require(fixture.eventually { provider.image(forFrame: 24) != nil })
        let loaded = try tileColor()
        #expect(min(loaded.redComponent, loaded.blueComponent) - loaded.greenComponent > 0.5, "\(loaded)")
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 0
        ))
    }

    private func thumbnail(width: Int, height: Int, color: CGColor) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func drawsSectionsWithTheSelectionHighlightedAndAnEmptyState() throws {
        let fixtureMedia = try EditorFixtureMedia.make()
        let canvas = canvas()
        canvas.content = TimelineContent(media: fixtureMedia, lastFrame: 47)
        canvas.editState.selectedRangeIDs = [Self.first]
        canvas.editState.markIn = 3
        func render() throws -> NSBitmapImageRep {
            let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
            canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
            return bitmap
        }
        func color(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat) throws -> NSColor {
            let scale = CGFloat(bitmap.pixelsWide) / canvas.bounds.width
            return try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB))
        }
        let bitmap = try render()
        // The selected section's bar is stronger than the other's; past the clip's end there is none.
        let laneY = TimelineCanvas.Layout.rangeTop + 8
        let selected = try color(bitmap, x: 30, y: laneY)
        let other = try color(bitmap, x: 80, y: laneY)
        let past = try color(bitmap, x: 200, y: laneY)
        #expect(selected.alphaComponent > 0 && selected != other)
        #expect(other != past)

        canvas.editState = TimelineEditState(layout: EditedLayout(
            edit: EditModel(), bounds: EditBounds(grid: FrameGrid(rate: FrameRate(numerator: 24, denominator: 1)!, frameCount: 48), duration: t(2, 1))
        ))
        #expect(canvas.accessibilityValue() as? String == "All sections deleted")
        _ = try render()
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

/// The edited clip playing in a real AVPlayer from a synthetic source: the gain tap runs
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
        // Hold the edited clip back so the source plays first.
        let gate = PreviewBuildGate()
        model.buildEditedPreview = gate.build
        model.player.player.volume = 0.05
        model.open(source)
        try await #require(fixture.eventually { fixture.recents.urls.count == 1 && gate.count == 1 })
        let item = try #require(model.player.player.currentItem)
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        try #require(tracks.count == 2)
        #expect(item.audioMix?.inputParameters.first?.trackID == tracks[1].trackID)
        #expect(item.tracks.filter { $0.assetTrack?.mediaType == .audio && $0.isEnabled }.map {
            $0.assetTrack?.trackID
        } == [tracks[1].trackID])
        model.seek(toSourceFrame: 50)
        model.player.shuttleForward()
        try await #require(fixture.eventually { model.gainTap.meter.reading().left > 0.05 })

        model.player.shuttleForward()
        #expect(model.player.rate == 2)
        model.gainTap.meter.reset()
        gate.release(1)
        try await #require(fixture.eventually { model.activeTimeline != nil && model.player.player.rate == 2 })
        #expect(model.player.player.currentItem?.asset is AVComposition)
        try await #require(fixture.eventually { model.gainTap.meter.reading().left > 0.05 })
        model.player.stop()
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
        while model.activeTimeline == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.activeTimeline != nil)
        // Cut out source frames 24…47: the clip joins 0…23 and 48…71.
        model.seek(toEditedFrame: 24)
        model.markInAtPlayhead()
        model.seek(toEditedFrame: 47)
        model.markOutAtPlayhead()
        model.deleteSelectedRange()
        model.setMasterGain(Decibels(12))
        model.player.player.volume = 0.05
        while model.activeTimeline?.segments.count != 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.activeTimeline?.segments.count == 2)
        model.player.goToStart()
        model.player.togglePlayPause()
        var loudest: Float = 0
        while ContinuousClock.now < deadline, model.player.currentFrame < 30 {
            loudest = max(loudest, model.gainTap.meter.reading().left)
            try await Task.sleep(for: .milliseconds(20))
        }
        model.player.stop()
        #expect(model.player.currentFrame >= 30, "Edited playback reached the second section")
        #expect(model.playheadSourceFrame >= 54)
        // The sine is about −18 dBFS; +12 dB lifts it to about −6 dBFS.
        #expect(loudest > 0.4, "Metered peak \(loudest)")
        model.close()
    }
}
