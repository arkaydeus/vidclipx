@preconcurrency import AVFoundation
import Foundation
import VidClipXCore

/// Cutting, audio adjustments, undo and the edited-clip player (spec §4.4–4.6).
///
/// The timeline and player show the edited clip: the kept sections joined in source order
/// (`EditedLayout`). Positions are edited frames on screen and source frames underneath, so a
/// playhead survives any edit.
///
/// Every change to the edit goes through `apply(_:_:)`, which records the previous edit on the
/// undo manager. Drags (section edges, sliders) run between `beginContinuousEdit()` and
/// `endContinuousEdit(_:)` so the whole gesture is one undo step.
extension EditorModel {
    // MARK: Playhead

    /// The kept sections, end to end (nil until a source is open).
    var layout: EditedLayout? { editBounds.map { EditedLayout(edit: edit, bounds: $0) } }

    /// The source frame under the playhead, whatever the player has loaded.
    var playheadSourceFrame: Int64 {
        if let activeTimeline { return activeTimeline.sourceFrame(forCompositionFrame: player.currentFrame) }
        if !player.isLoaded, let parkedSourceFrame { return parkedSourceFrame }
        return player.currentFrame
    }

    /// The playhead in the edited clip.
    var playheadFrame: Int64 { layout?.editedFrame(forSourceFrame: playheadSourceFrame) ?? 0 }

    /// Moves the playhead to a frame of the edited clip.
    func scrub(toEditedFrame frame: Int64) {
        guard let layout, !layout.isEmpty else { return }
        scrub(toSourceFrame: layout.sourceFrame(forEditedFrame: frame))
    }

    func seek(toEditedFrame frame: Int64) {
        guard let layout, !layout.isEmpty else { return }
        seek(toSourceFrame: layout.sourceFrame(forEditedFrame: frame))
    }

    /// Moves the playhead to a source frame. A deleted frame goes to the start of the next section.
    func scrub(toSourceFrame frame: Int64) {
        player.scrub(toFrame: activeTimeline?.compositionFrame(forSourceFrame: frame) ?? frame)
    }

    func seek(toSourceFrame frame: Int64) {
        player.seek(toFrame: activeTimeline?.compositionFrame(forSourceFrame: frame) ?? frame)
    }

    // MARK: Selection

    /// The first selected section, in timeline order. Setting it selects only that section.
    var selectedRangeID: UUID? {
        get { edit.ranges.first { selectedRangeIDs.contains($0.id) }?.id }
        set { selectedRangeIDs = newValue.map { [$0] } ?? [] }
    }

    /// The selected section when exactly one is selected.
    var selectedRange: KeepRange? {
        guard selectedRangeIDs.count == 1 else { return nil }
        return selectedRangeID.flatMap(edit.range(id:))
    }

    func selectRange(_ id: UUID?) {
        selectedRangeID = id.flatMap { edit.range(id: $0)?.id }
    }

    /// Selects a section and moves the playhead to its first frame.
    func showRange(_ id: UUID) {
        guard let range = edit.range(id: id), let editBounds else { return }
        selectRange(id)
        seek(toSourceFrame: editBounds.frame(atOrAfter: range.start))
    }

    private func pruneSelection() {
        let kept = selectedRangeIDs.filter { edit.range(id: $0) != nil }
        if kept != selectedRangeIDs { selectedRangeIDs = kept }
    }

    // MARK: Cutting

    var canSplitAtPlayhead: Bool {
        guard let editBounds, isReady else { return false }
        var copy = edit
        return copy.split(atEditedFrame: playheadFrame, in: editBounds) != nil
    }

    var canDeleteRange: Bool { !sectionsToDelete.isEmpty }

    /// The selected sections, or the one under the playhead when none is selected.
    private var sectionsToDelete: [UUID] {
        let selected = edit.ranges.filter { selectedRangeIDs.contains($0.id) }.map(\.id)
        if !selected.isEmpty { return selected }
        guard let editBounds, activeTimeline != nil || player.isLoaded else { return [] }
        return edit.range(containing: editBounds.boundary(ofFrame: playheadSourceFrame)).map { [$0.id] } ?? []
    }

    /// Scissors and ⌘B: cuts the section under the playhead where its frame starts and selects
    /// the right-hand part.
    func splitAtPlayhead() {
        guard let editBounds else { return }
        let frame = playheadFrame
        var right: UUID?
        apply("Split Section") { right = $0.split(atEditedFrame: frame, in: editBounds) }
        if let right { selectedRangeID = right }
    }

    /// Delete: removes the selected sections (or the one under the playhead). The rest close up.
    func deleteSelectedRange() {
        deleteSections(sectionsToDelete)
    }

    func deleteRange(id: UUID) {
        deleteSections([id])
    }

    private func deleteSections(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        apply(ids.count == 1 ? "Delete Section" : "Delete Sections") { edit in
            for id in ids { edit.removeRange(id: id) }
        }
        selectedRangeIDs.subtract(ids)
    }

    /// Adds a section from frames `first...last` (source frames). Overlapping sections merge.
    func addRange(frames first: Int64, through last: Int64) {
        guard let editBounds else { return }
        var added: UUID?
        apply("Add Section") { added = $0.addRange(frames: first, through: last, in: editBounds) }
        clearMarks()
        if let added { selectedRangeID = added }
    }

    // MARK: Marks

    /// I: sets the in point at the playhead. With an out point at or after it, marks the section.
    func markInAtPlayhead() {
        guard isReady, !edit.isEmpty else { return }
        let frame = playheadSourceFrame
        if let out = markOut, out >= frame {
            markSection(from: frame, through: out)
        } else {
            markOut = nil
            markIn = frame
        }
    }

    /// O: sets the out point (the last frame of the section). With an in point at or before it,
    /// marks the section.
    func markOutAtPlayhead() {
        guard isReady, !edit.isEmpty else { return }
        let frame = playheadSourceFrame
        if let markIn, frame >= markIn {
            markSection(from: markIn, through: frame)
        } else {
            markIn = nil
            markOut = frame
        }
    }

    func clearMarks() {
        markIn = nil
        markOut = nil
    }

    /// Cuts at the in and out points and selects the sections between them: one undo step.
    private func markSection(from first: Int64, through last: Int64) {
        guard let editBounds else { return }
        var marked: [UUID] = []
        apply("Mark Section") { marked = $0.markSection(fromSourceFrame: first, throughSourceFrame: last, in: editBounds) }
        clearMarks()
        if !marked.isEmpty { selectedRangeIDs = Set(marked) }
    }

    // MARK: Edge drags

    /// Starts trimming a section edge on the timeline: one undo step for the whole drag. The
    /// player shows the source meanwhile, so it can follow the edge into deleted material.
    func beginRangeDrag(_ edge: EditModel.Edge, ofRange id: UUID) {
        guard isReady, let range = edit.range(id: id), let editBounds else { return }
        rangeDrag = (id, edge, edge == .start ? range.start : range.end)
        beginContinuousEdit()
        player.stop()
        previewGeneration += 1
        previewTask?.cancel()
        previewTask = nil
        loadSourcePreview(startFrame: Self.edgeFrame(edge, of: range, in: editBounds), rate: 0)
    }

    /// Moves the dragged edge by the pointer's movement on the edited timeline since the drag began.
    func dragRangeEdge(by delta: RationalTime) {
        guard let rangeDrag, let editBounds else { return }
        apply("Adjust Section") {
            $0.trimEdge(rangeDrag.edge, ofRange: rangeDrag.id, from: rangeDrag.origin, by: delta, in: editBounds)
        }
        guard activeTimeline == nil, let range = edit.range(id: rangeDrag.id) else { return }
        player.scrub(toFrame: Self.edgeFrame(rangeDrag.edge, of: range, in: editBounds))
    }

    /// Ends the drag; the edited clip is rebuilt with the playhead on the edge.
    func endRangeDrag() {
        guard rangeDrag != nil else { return }
        rangeDrag = nil
        endContinuousEdit("Adjust Section")
    }

    /// The first kept frame for a start edge, the last kept frame for an end edge.
    private static func edgeFrame(_ edge: EditModel.Edge, of range: KeepRange, in bounds: EditBounds) -> Int64 {
        edge == .start ? bounds.frame(atOrAfter: range.start) : max(0, bounds.frame(atOrAfter: range.end) - 1)
    }

    // MARK: Audio

    func setMasterGain(_ gain: Decibels) {
        apply("Change Master Gain") { $0.setMasterGain(gain) }
    }

    func setGain(_ gain: Decibels, ofRange id: UUID) {
        apply("Change Section Gain") { $0.setGain(gain, ofRange: id) }
    }

    /// `nil` returns the edge to the default fade length from Settings.
    func setFade(_ edge: EditModel.Edge, ofRange id: UUID, to length: RationalTime?) {
        apply(edge == .start ? "Change Fade In" : "Change Fade Out") { $0.setFade(edge, ofRange: id, to: length) }
    }

    /// The Settings value is a preference, not an edit: it isn't undoable.
    func defaultFadeChanged() {
        edit.setDefaultFade(editingSettings.defaultFade)
        continuousEditSnapshot?.setDefaultFade(editingSettings.defaultFade)
        editDidChange()
    }

    /// Replaces the whole edit (opening a project for the source that is already open), as one
    /// undoable step.
    func replaceEdit(with replacement: EditModel, actionName: String) {
        guard isReady, let editBounds else { return }
        let updated = replacement.normalized(in: editBounds)
        if updated != edit {
            let previous = edit
            edit = updated
            registerUndo(restoring: previous, actionName: actionName, restoresDefaultFade: true)
            editDidChange()
        }
        pruneSelection()
        clearMarks()
    }

    // MARK: Undo

    /// Gives the editor the window's undo manager, so Edit → Undo and ⌘Z reach its edits.
    func attach(undoManager newManager: UndoManager?) {
        guard let newManager, newManager !== undoManager else { return }
        undoManager.removeAllActions(withTarget: self)
        undoManager = newManager
    }

    func beginContinuousEdit() {
        if continuousEditSnapshot == nil { continuousEditSnapshot = edit }
    }

    /// Ends a drag: one undo step for the whole gesture, and the edited clip catches up.
    func endContinuousEdit(_ actionName: String) {
        guard let snapshot = continuousEditSnapshot else { return }
        continuousEditSnapshot = nil
        if snapshot != edit { registerUndo(restoring: snapshot, actionName: actionName) }
        editDidChange()
    }

    /// Applies one change to the edit and records it for undo (once per gesture when continuous).
    func apply(_ actionName: String, _ change: (inout EditModel) -> Void) {
        guard isReady else { return }
        let previous = edit
        var updated = edit
        change(&updated)
        guard updated != previous else { return }
        edit = updated
        if continuousEditSnapshot == nil { registerUndo(restoring: previous, actionName: actionName) }
        editDidChange()
    }

    /// Each edit is its own undo group, so it undoes alone even when several happen in one
    /// event (a window's manager also groups by event; the nested group changes nothing there).
    private func registerUndo(restoring snapshot: EditModel, actionName: String, restoresDefaultFade: Bool = false) {
        hasEditHistory = true
        let manager = undoManager
        let grouped = !manager.isUndoing && !manager.isRedoing
        if grouped { manager.beginUndoGrouping() }
        manager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.restore(snapshot, actionName: actionName, restoresDefaultFade: restoresDefaultFade) }
        }
        manager.setActionName(actionName)
        if grouped { manager.endUndoGrouping() }
    }

    /// Undo and redo: swaps in the snapshot and registers the opposite step.
    private func restore(_ snapshot: EditModel, actionName: String, restoresDefaultFade: Bool) {
        guard let editBounds else { return }
        continuousEditSnapshot = nil
        let previous = edit
        var restored = snapshot.normalized(in: editBounds)
        // Ordinary edit undo keeps the current fade. A project replacement restores its saved fade.
        if !restoresDefaultFade { restored.setDefaultFade(edit.defaultFade) }
        edit = restored
        registerUndo(restoring: previous, actionName: actionName, restoresDefaultFade: restoresDefaultFade)
        pruneSelection()
        editDidChange()
    }

    // MARK: Player

    /// Keeps the player in step with the edit: new gains and fades reach the tap at once; a
    /// split only remaps the loaded composition; other timing changes rebuild it (after a drag
    /// ends). With no sections left the player is emptied.
    func editDidChange() {
        guard isReady else { return }
        session?.editorEditDidChange(self)
        // A build in progress applies the current gains when it finishes, and rebuilds if the
        // sections moved meanwhile.
        if previewTask != nil { return }
        if let activeTimeline, Self.layout(of: edit) == activeTimeline.segments.map(Self.Span.init) {
            gainTap.update(activeTimeline.envelope(for: edit))
        } else if let activeTimeline, let editBounds, !edit.isEmpty,
                  EditedLayout(edit: edit, bounds: editBounds).keptSpans == activeTimeline.layout.keptSpans {
            // The same frames in the same order: keep the composition, update the sections.
            let timeline = EditedTimeline(edit: edit, bounds: editBounds)
            self.activeTimeline = timeline
            gainTap.update(timeline.envelope(for: edit))
        } else if continuousEditSnapshot == nil {
            reloadPreview()
        }
    }

    struct Span: Hashable {
        var id: UUID
        var start: RationalTime
        var end: RationalTime

        init(_ range: KeepRange) {
            (id, start, end) = (range.id, range.start, range.end)
        }

        init(_ segment: EditedTimeline.Segment) {
            (id, start, end) = (segment.rangeID, segment.sourceStart, segment.sourceEnd)
        }
    }

    static func layout(of edit: EditModel) -> [Span] { edit.ranges.map(Span.init) }

    /// Builds and loads the edited clip, keeping the playhead's source frame and playback.
    func reloadPreview() {
        guard isReady, let editBounds, let previewBuilder else { return }
        previewGeneration += 1
        let generation = previewGeneration
        previewTask?.cancel()
        previewTask = nil
        guard !edit.isEmpty else {
            parkPlayer()
            return
        }
        let timeline = EditedTimeline(edit: edit, bounds: editBounds)
        let layout = Self.layout(of: edit)
        let ready: () -> Void = { [weak self] in self?.firstPreviewReady() }
        previewTask = Task {
            do {
                let preview = try await buildEditedPreview(previewBuilder, timeline)
                guard generation == previewGeneration, !Task.isCancelled else { return }
                previewTask = nil
                guard Self.layout(of: edit) == layout else {
                    editDidChange()
                    return
                }
                let sourceFrame = liveSourceFrame
                let rate = player.rate
                gainTap.update(timeline.envelope(for: edit))
                let item = AVPlayerItem(asset: preview.composition)
                if let trackID = preview.audioTrackID { item.audioMix = gainTap.audioMix(trackID: trackID) }
                activeTimeline = timeline
                editedPreviewError = nil
                parkedSourceFrame = nil
                player.load(
                    item, grid: timeline.grid, duration: timeline.duration,
                    startFrame: timeline.compositionFrame(forSourceFrame: sourceFrame), preservingScrub: true,
                    onReady: ready
                )
                if rate != 0 { player.resume(rate: rate) }
            } catch {
                guard generation == previewGeneration, !Task.isCancelled else { return }
                previewTask = nil
                guard Self.layout(of: edit) == layout else {
                    editDidChange()
                    return
                }
                editedPreviewFailed(error.localizedDescription, at: liveSourceFrame)
            }
        }
    }

    /// No sections: nothing to play. The playhead's source frame is kept for when one returns.
    private func parkPlayer() {
        guard player.isLoaded || activeTimeline != nil else { return }
        parkedSourceFrame = liveSourceFrame
        activeTimeline = nil
        gainTap.update(.passThrough)
        player.unload()
    }

    private func firstPreviewReady() {
        let ready = onFirstPreviewReady
        onFirstPreviewReady = nil
        ready?()
    }

    private var liveSourceFrame: Int64 {
        if let activeTimeline { return activeTimeline.sourceFrame(forCompositionFrame: player.liveFrame) }
        if !player.isLoaded, let parkedSourceFrame { return parkedSourceFrame }
        return player.liveFrame
    }

    /// The edited clip couldn't be built or played: the source plays instead, with the reason,
    /// until the next edit builds it again.
    func editedPreviewFailed(_ message: String, at sourceFrame: Int64) {
        editedPreviewError = message
        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
        loadSourcePreview(startFrame: sourceFrame, rate: 0)
    }

    /// The preview file, with the meter tap on the same audio track the edited clip plays.
    func loadSourcePreview(
        startFrame: Int64?, rate: Float, preservingScrub: Bool = false, onReady: (() -> Void)? = nil
    ) {
        guard let media = playbackMedia, let previewBuilder else { return }
        activeTimeline = nil
        gainTap.update(.passThrough)
        let item = AVPlayerItem(asset: previewBuilder.asset)
        let audioID = previewBuilder.sourceAudioTrackID
        if let audioID { item.audioMix = gainTap.audioMix(trackID: audioID) }
        player.load(
            item, grid: media.frameGrid, duration: media.duration, startFrame: startFrame, preservingScrub: preservingScrub
        ) { [weak self, weak item] in
            if let item, let audioID {
                for track in item.tracks where track.assetTrack?.mediaType == .audio {
                    track.isEnabled = track.assetTrack?.trackID == audioID
                }
            }
            onReady?()
            self?.firstPreviewReady()
        }
        if rate != 0 { player.resume(rate: rate) }
    }

    // MARK: Lifecycle

    func prepareEditing(for media: IngestedMedia, builder: EditedPreviewBuilder, preservingEdit: Bool) {
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        if preservingEdit {
            edit.normalize(in: bounds)
            selectedRangeIDs = selectedRangeIDs.filter { edit.range(id: $0) != nil }
            markIn = markIn.map { min($0, bounds.lastFrame) }
            markOut = markOut.map { min($0, bounds.lastFrame) }
        }
        editBounds = bounds
        previewBuilder = builder
    }

    func clearPreviewPlayback() {
        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
        if let snapshot = continuousEditSnapshot, edit != snapshot {
            registerUndo(restoring: snapshot, actionName: "Adjust Edit")
        }
        continuousEditSnapshot = nil
        rangeDrag = nil
        activeTimeline = nil
        parkedSourceFrame = nil
        onFirstPreviewReady = nil
        editedPreviewError = nil
        previewBuilder = nil
        gainTap.update(.passThrough)
        gainTap.meter.reset()
    }

    func resetEditing() {
        clearPreviewPlayback()
        undoManager.removeAllActions(withTarget: self)
        hasEditHistory = false
        edit = EditModel(defaultFade: editingSettings.defaultFade)
        selectedRangeIDs = []
        clearMarks()
        editBounds = nil
    }
}
