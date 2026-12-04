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

    /// Two sections selected (a mark across a cut) still fits: the count and Delete Sections wrap.
    @Test func editBarFitsWithSeveralSectionsSelected() async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { model.isReady && model.activeTimeline != nil })
        let media = try #require(model.media)
        model.seek(toEditedFrame: 12)
        model.splitAtPlayhead()
        model.selectedRangeIDs = Set(model.edit.ranges.map(\.id))
        #expect(model.selectedRangeIDs.count == 2)
        #expect(model.selectedRange == nil)

        let size = NSHostingController(rootView: EditBar(media: media).environment(model))
            .sizeThatFits(in: CGSize(width: 480, height: CGFloat.greatestFiniteMagnitude))
        #expect(size.width <= 480)
    }

    /// Each section on the timeline is a VoiceOver button; pressing it selects the section the
    /// way clicking does, so the edit bar shows its gain and fades.
    @Test func timelineSectionsAreAccessibleButtons() async throws {
        let fixture = try EditorFixture()
        let model = fixture.model
        model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { model.isReady && model.activeTimeline != nil })
        model.seek(toEditedFrame: 12)
        model.splitAtPlayhead()
        let ids = model.edit.ranges.map(\.id)
        #expect(ids.count == 2)

        let canvas = TimelineCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 174))
        var shown: [UUID] = []
        canvas.onShowRange = { shown.append($0) }
        canvas.editState = TimelineEditState(layout: model.layout, selectedRangeIDs: [ids[1]])

        let sections = try #require(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(sections.map { $0.accessibilityLabel() } == ["Section 1", "Section 2"])
        #expect(sections.allSatisfy { $0.accessibilityRole() == .button })
        #expect(sections.map { $0.isAccessibilitySelected() } == [false, true])
        #expect((canvas.accessibilitySelectedChildren() as? [NSAccessibilityElement])?.count == 1)

        #expect(sections[0].accessibilityPerformPress())
        #expect(shown == [ids[0]])

        // The elements follow the edit: after a delete only one section is left, and a stale
        // element no longer acts.
        model.selectRange(ids[0])
        model.deleteSelectedRange()
        canvas.editState = TimelineEditState(layout: model.layout, selectedRangeIDs: [])
        let remaining = try #require(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(remaining.map { $0.accessibilityLabel() } == ["Section 1"])
        #expect(!sections[0].accessibilityPerformPress())
        #expect(shown == [ids[0]])
    }

    /// The private sidebar glass variant is only set when both accessors exist, so an object
    /// without them falls back instead of raising. On macOS 26+ this also fails loudly if an OS
    /// update removes the variant, rather than the toolbar silently changing colour.
    @Test func sidebarGlassVariantIsGuarded() {
        #expect(!SidebarGlassVariant.apply(to: NSView()))
        if #available(macOS 26, *) {
            #expect(SidebarGlassVariant.apply(to: NSGlassEffectView()))
        }
    }

    /// The live inspector: stacked when tall, a picker when short, and the picked tab is what
    /// a new inspector starts on.
    @Test func inspectorSwitchesToThePickerWhenShortAndRemembersTheTab() async throws {
        let saved = InspectorTab.remembered
        defer { InspectorTab.remembered = saved }
        InspectorTab.remembered = .source

        let fixture = try EditorFixture()
        let model = fixture.model
        model.open(try fixture.file("clip.mp4"))
        try await #require(fixture.eventually { model.isReady })
        let settings = DownloadSettingsModel(defaults: UserDefaults(suiteName: fixture.suite)!)
        let library = LibraryModel(settings: settings)

        func host(height: CGFloat) -> (NSWindow, NSHostingView<some View>) {
            let view = NSHostingView(rootView: InspectorView().environment(model).environment(library))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 260, height: height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = view
            return (window, view)
        }

        func picker(in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl { return control }
            return view.subviews.lazy.compactMap { picker(in: $0) }.first
        }

        let (window, tall) = host(height: 2000)
        for _ in 0..<5 {
            tall.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(picker(in: tall) == nil)

        // Shorter than the details: the picker appears.
        window.setContentSize(NSSize(width: 260, height: 120))
        try await #require(fixture.eventually { tall.layoutSubtreeIfNeeded(); return picker(in: tall) != nil })
        let control = try #require(picker(in: tall))
        #expect(control.segmentCount == 2)
        #expect(control.selectedSegment == 0)

        // Picking Video is remembered, and a new inspector opens on it.
        control.selectedSegment = 1
        _ = control.sendAction(control.action, to: control.target)
        try await #require(fixture.eventually { InspectorTab.remembered == .video })

        let (_, other) = host(height: 120)
        try await #require(fixture.eventually { other.layoutSubtreeIfNeeded(); return picker(in: other) != nil })
        #expect(picker(in: other)?.selectedSegment == 1)
        withExtendedLifetime(window) {}
    }
}
