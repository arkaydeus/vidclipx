import Foundation
import Testing
@testable import VidClipXCore

private let rate24 = FrameRate(numerator: 24, denominator: 1)!
/// 2 s at 24 fps: frames 0…47, end at 2 s.
private let bounds24 = EditBounds(grid: FrameGrid(rate: rate24, frameCount: 48), duration: RationalTime(value: 2, timescale: 1))

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }
private func frame(_ n: Int64) -> RationalTime { bounds24.boundary(ofFrame: n) }

/// Frames 6…11 and 24…35 kept: an 18-frame edited clip with a cut after edited frame 5.
private func twoSections() -> (EditModel, UUID, UUID) {
    var edit = EditModel()
    let first = edit.addRange(frames: 6, through: 11, in: bounds24)!
    let second = edit.addRange(frames: 24, through: 35, in: bounds24)!
    return (edit, first, second)
}

/// The ripple timeline (spec §4.4): kept sections end to end, mapped to and from the source.
@Suite struct EditedLayoutTests {
    @Test func aNewSourceStartsAsOneSectionCoveringTheWholeSource() {
        let edit = EditModel.wholeSource(in: bounds24, defaultFade: t(1, 10))
        #expect(edit.ranges.count == 1)
        #expect(edit.ranges[0].start == .zero)
        #expect(edit.ranges[0].end == t(2, 1))
        #expect(edit.defaultFade == t(1, 10))
        #expect(edit.normalized(in: bounds24) == edit)

        // A partial last frame ends at the source's duration.
        let short = EditBounds(grid: FrameGrid(rate: rate24), duration: t(199, 100))
        #expect(EditModel.wholeSource(in: short).ranges.map(\.end) == [t(199, 100)])
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        #expect(layout.frameCount == 48)
        #expect(layout.duration == t(2, 1))
        #expect(layout.sourceFrame(forEditedFrame: 30) == 30)
    }

    @Test func sectionsSitEndToEndInSourceOrder() {
        let (edit, first, second) = twoSections()
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        #expect(layout.sections.map(\.rangeID) == [first, second])
        #expect(layout.sections.map(\.compositionStart) == [.zero, t(1, 4)])
        #expect(layout.duration == t(3, 4))
        #expect(layout.frameCount == 18)
        #expect(layout.lastFrame == 17)
        #expect(layout.keptSpans == [
            EditedLayout.SourceSpan(start: frame(6), end: frame(12)), EditedLayout.SourceSpan(start: frame(24), end: frame(36)),
        ])
        #expect(EditedLayout(edit: EditModel(), bounds: bounds24).isEmpty)
        #expect(EditedLayout(edit: EditModel(), bounds: bounds24).lastFrame == 0)
    }

    @Test func mapsFramesBetweenTheEditedClipAndTheSource() {
        let (edit, _, _) = twoSections()
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        #expect(layout.sourceFrame(forEditedFrame: 0) == 6)
        #expect(layout.sourceFrame(forEditedFrame: 5) == 11)
        #expect(layout.sourceFrame(forEditedFrame: 6) == 24)
        #expect(layout.sourceFrame(forEditedFrame: 17) == 35)
        #expect(layout.sourceFrame(forEditedFrame: 99) == 35)
        #expect(layout.editedFrame(forSourceFrame: 8) == 2)
        #expect(layout.editedFrame(forSourceFrame: 30) == 12)
        // Deleted frames land on the start of the next section; after the last, on the final frame.
        #expect(layout.editedFrame(forSourceFrame: 0) == 0)
        #expect(layout.editedFrame(forSourceFrame: 15) == 6)
        #expect(layout.editedFrame(forSourceFrame: 40) == 17)
        #expect(layout.sectionIndex(containingEditedFrame: 5) == 0)
        #expect(layout.sectionIndex(containingEditedFrame: 6) == 1)
        #expect(layout.sectionIndex(containingSourceFrame: 15) == nil)
        #expect(layout.sectionIndex(containingSourceFrame: 24) == 1)

        // Every edited frame round-trips through its source frame.
        let timeline = EditedTimeline(edit: edit, bounds: bounds24)
        for editedFrame in 0..<layout.frameCount {
            #expect(layout.editedFrame(forSourceFrame: layout.sourceFrame(forEditedFrame: editedFrame)) == editedFrame)
            #expect(layout.sourceFrame(forEditedFrame: editedFrame) == timeline.sourceFrame(forCompositionFrame: editedFrame))
            #expect(layout.editedTime(ofFrame: editedFrame) == timeline.grid.time(ofFrame: editedFrame))
        }
    }

    @Test func mapsTimesForDrawingAndClicks() {
        let (edit, _, _) = twoSections()
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        #expect(layout.editedTime(ofFrame: 6) == t(1, 4))
        #expect(layout.editedTime(ofFrame: 18) == t(3, 4))
        #expect(layout.editedFrame(at: .zero) == 0)
        #expect(layout.editedFrame(at: t(1, 4) - t(1, 1000)) == 5)
        #expect(layout.editedFrame(at: t(1, 4)) == 6)
        #expect(layout.editedFrame(at: t(5, 1)) == 17)
        #expect(layout.editedFrame(at: t(-1, 1)) == 0)
        #expect(layout.sourceTime(forEditedTime: t(1, 4)) == frame(24))
        #expect(layout.sourceTime(forEditedTime: t(3, 4)) == frame(36))
        #expect(layout.sourceTime(forEditedTime: t(1, 1)) == nil)
        #expect(layout.editedTime(forSourceTime: frame(25)) == t(7, 24))
        #expect(layout.editedTime(forSourceTime: frame(15)) == nil)

        let pieces = layout.pieces(fromSeconds: 0.3, toSeconds: 0.4)
        #expect(pieces.map(\.index) == [1])
        #expect(abs(pieces[0].sourceSeconds(atEditedSeconds: 0.25) - 1) < 1e-9)
        #expect(layout.pieces(fromSeconds: 0, toSeconds: 1).count == 2)

        // Keyframes at 0, 0.5, 1 and 1.5 s: only 1 s falls in a section (the second, at 0.25 + 0).
        let keyframes = layout.editedSeconds(ofSortedSourceSeconds: [0, 0.5, 1, 1.5], fromSeconds: 0, toSeconds: 1)
        #expect(keyframes.count == 1)
        #expect(abs(keyframes[0] - 0.25) < 1e-9)
    }

    @Test func hitTestsEdgesAndSections() {
        let (edit, first, second) = twoSections()
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        let tolerance = 0.02
        #expect(layout.hit(atSeconds: 0.01, tolerance: tolerance) == .edge(first, .start))
        #expect(layout.hit(atSeconds: 0.1, tolerance: tolerance) == .section(first))
        // On the shared boundary at 0.25 s, the side the pointer is on wins.
        #expect(layout.hit(atSeconds: 0.245, tolerance: tolerance) == .edge(first, .end))
        #expect(layout.hit(atSeconds: 0.255, tolerance: tolerance) == .edge(second, .start))
        #expect(layout.hit(atSeconds: 0.5, tolerance: tolerance) == .section(second))
        #expect(layout.hit(atSeconds: 0.76, tolerance: tolerance) == .edge(second, .end))
        #expect(layout.hit(atSeconds: 1.5, tolerance: tolerance) == nil)
        #expect(layout.section(atSeconds: 0.75) == nil)
    }

    @Test func drawingPositionsOnFrameBoundariesResolveToTheFrameOnTheRight() {
        var edit = EditModel()
        _ = edit.addRange(frames: 0, through: 1, in: bounds24)
        _ = edit.addRange(frames: 24, through: 47, in: bounds24)
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        for scale in [96.0, 137.0, 219.3] {
            let cut = layout.editedTime(ofFrame: 2).seconds * scale
            #expect(layout.editedFrame(atPosition: cut.nextDown, unitsPerSecond: scale) == 1)
            #expect(layout.editedFrame(atPosition: cut, unitsPerSecond: scale) == 2)
            #expect(layout.editedFrame(atPosition: -1, unitsPerSecond: scale) == 0)
            #expect(layout.editedFrame(atPosition: layout.duration.seconds * scale, unitsPerSecond: scale) == 25)
        }
    }

    @Test func splitsAtAnEditedFrame() {
        let (initial, first, second) = twoSections()
        var edit = initial
        // Edited frame 9 is source frame 27.
        let right = edit.split(atEditedFrame: 9, in: bounds24)
        #expect(right != nil)
        #expect(edit.ranges.map(\.start) == [frame(6), frame(24), frame(27)])
        #expect(edit.ranges.map(\.id).prefix(2) == [first, second])
        // A section's first frame is already a boundary.
        #expect(edit.split(atEditedFrame: 6, in: bounds24) == nil)
        #expect(edit.split(atEditedFrame: 0, in: bounds24) == nil)
        #expect(edit.split(atEditedFrame: 18, in: bounds24) == nil)
        #expect(edit.ranges.count == 3)
    }

    @Test func deletingASectionClosesUpTheTimeline() {
        let (initial, first, second) = twoSections()
        var edit = initial
        edit.removeRange(id: first)
        let layout = EditedLayout(edit: edit, bounds: bounds24)
        #expect(layout.sections.map(\.rangeID) == [second])
        #expect(layout.sections[0].compositionStart == .zero)
        #expect(layout.frameCount == 12)
        #expect(layout.sourceFrame(forEditedFrame: 0) == 24)
    }

    @Test func marksCutAtBothPointsAndSelectTheSectionBetween() {
        var edit = EditModel.wholeSource(in: bounds24)
        let marked = edit.markSection(fromEditedFrame: 12, throughEditedFrame: 23, in: bounds24)
        #expect(edit.ranges.map(\.start) == [.zero, frame(12), frame(24)])
        #expect(marked == [edit.ranges[1].id])
        edit.removeRange(id: marked[0])
        #expect(EditedLayout(edit: edit, bounds: bounds24).frameCount == 36)

        // In and out in edited frames after a delete: edited 10…13 is source 10, 11, 24, 25.
        var spanning = edit
        let across = spanning.markSection(fromEditedFrame: 13, throughEditedFrame: 10, in: bounds24)
        #expect(spanning.ranges.map(\.start) == [.zero, frame(10), frame(24), frame(26)])
        #expect(across == [spanning.ranges[1].id, spanning.ranges[2].id])

        // Points already on edges need no cut.
        var exact = edit
        let whole = exact.markSection(fromSourceFrame: 24, throughSourceFrame: 47, in: bounds24)
        #expect(exact == edit)
        #expect(whole == [edit.ranges[1].id])
        var empty = EditModel()
        #expect(empty.markSection(fromEditedFrame: 0, throughEditedFrame: 3, in: bounds24).isEmpty)
    }

    @Test func outwardTrimsRecoverDeletedSourceUpToTheNeighbour() {
        let (initial, first, second) = twoSections()
        var edit = initial
        // The first section's end, dragged 1 s right on the edited timeline, stops at the next section.
        edit.trimEdge(.end, ofRange: first, from: frame(12), by: t(1, 1), in: bounds24)
        #expect(edit.range(id: first)?.end == frame(24))
        // Inward trims as before, keeping a frame.
        edit.trimEdge(.end, ofRange: first, from: frame(24), by: t(-5, 24), in: bounds24)
        #expect(edit.range(id: first)?.end == frame(19))
        edit.trimEdge(.start, ofRange: second, from: frame(24), by: t(-1, 1), in: bounds24)
        #expect(edit.range(id: second)?.start == frame(19))
        edit.trimEdge(.start, ofRange: first, from: frame(6), by: t(-1, 1), in: bounds24)
        #expect(edit.range(id: first)?.start == .zero)
        edit.trimEdge(.end, ofRange: second, from: frame(36), by: t(1, 1), in: bounds24)
        #expect(edit.range(id: second)?.end == t(2, 1))
        edit.trimEdge(.start, ofRange: second, from: frame(19), by: t(5, 1), in: bounds24)
        #expect(edit.range(id: second)?.start == frame(47))
    }
}
