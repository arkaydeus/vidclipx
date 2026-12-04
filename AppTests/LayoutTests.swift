import AppKit
import SwiftUI
import Testing
import VidClipXCore
@testable import VidClipX

/// The edit bar's wrapping and the inspector's stacked-or-tabbed choice (spec §7).
@MainActor
@Suite struct LayoutTests {
    @Test func editBarRowsWrapOnlyWhenTheNextGroupDoesNotFit() {
        // Everything on one row when it fits, spacing included.
        #expect(EditBarLayout.rows(widths: [100, 200, 50], spacing: 20, maxWidth: 390) == [0..<3])
        // One point short: the last group moves to a second row.
        #expect(EditBarLayout.rows(widths: [100, 200, 50], spacing: 20, maxWidth: 389) == [0..<2, 2..<3])
        #expect(EditBarLayout.rows(widths: [300, 250, 100], spacing: 20, maxWidth: 400) == [0..<1, 1..<3])
        // A group wider than the bar gets a row of its own rather than an empty row before it.
        #expect(EditBarLayout.rows(widths: [500, 100], spacing: 20, maxWidth: 400) == [0..<1, 1..<2])
        #expect(EditBarLayout.rows(widths: [], spacing: 20, maxWidth: 400) == [])
        #expect(EditBarLayout.rows(widths: [100, 100], spacing: 20, maxWidth: .infinity) == [0..<2])
    }

    @Test func inspectorStacksSourceAndVideoOnlyWhenBothFit() {
        #expect(InspectorLayout.isStacked(contentHeight: 600, availableHeight: 700))
        #expect(InspectorLayout.isStacked(contentHeight: 700, availableHeight: 700))
        #expect(!InspectorLayout.isStacked(contentHeight: 701, availableHeight: 700))
        // Stacked until both heights are known, so the picker doesn't flash on open.
        #expect(InspectorLayout.isStacked(contentHeight: 0, availableHeight: 300))
        #expect(InspectorLayout.isStacked(contentHeight: 900, availableHeight: 0))
    }

    @Test func inspectorRemembersTheChosenTabForTheRun() {
        let saved = InspectorTab.remembered
        defer { InspectorTab.remembered = saved }
        InspectorTab.remembered = .video
        #expect(InspectorTab.remembered == .video)
        #expect(InspectorTab.allCases.map(\.title) == ["Source", "Video"])
    }

    /// The edit bar never asks for more width than the transport bar needs at the window's
    /// minimum size: it wraps instead, whatever is selected or marked.
    @Test func editBarFitsTheMinimumEditorWidthInEveryState() async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { model.isReady && model.activeTimeline != nil })
        let media = try #require(model.media)
        let width: CGFloat = 480

        func measure() -> NSSize {
            NSHostingController(rootView: EditBar(media: media).environment(model))
                .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        }

        let idle = measure()
        #expect(idle.width <= width)

        model.selectRange(try #require(model.edit.ranges.first?.id))
        let fades = try #require(model.selectedRangeID)
        model.setFade(.start, ofRange: fades, to: FadeControl.customLength(enabled: true, defaultFade: model.edit.defaultFade))
        model.seek(toSourceFrame: 24)
        model.markInAtPlayhead()
        #expect(model.markIn != nil)
        let busy = measure()
        #expect(busy.width <= width)
        // The extra groups wrap onto more rows rather than widening the bar.
        #expect(busy.height > idle.height)
    }
}
