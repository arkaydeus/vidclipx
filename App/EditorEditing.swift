@preconcurrency import AVFoundation
import Foundation
import VidClipXCore

/// Cutting, audio adjustments, undo and the Source/Edited preview (spec §4.4–4.6).
///
/// Every change to the edit goes through `apply(_:_:)`, which records the previous edit on the
/// undo manager. Drags (range edges, sliders) run between `beginContinuousEdit()` and
/// `endContinuousEdit(_:)` so the whole gesture is one undo step.
extension EditorModel {
    // MARK: Playhead

    /// The source frame under the playhead, in either preview mode.
    var playheadSourceFrame: Int64 {
        if let activeTimeline { return activeTimeline.sourceFrame(forCompositionFrame: player.currentFrame) }
        return player.currentFrame
    }

    var selectedRange: KeepRange? { selectedRangeID.flatMap(edit.range(id:)) }

    var canSplitAtPlayhead: Bool {
        guard let editBounds else { return false }
        let point = editBounds.boundary(ofFrame: playheadSourceFrame)
        return edit.ranges.contains { $0.start < point && point < $0.end }
    }

    var canDeleteRange: Bool { rangeToDelete != nil }

    private var rangeToDelete: KeepRange? {
        selectedRange ?? editBounds.flatMap { edit.range(containing: $0.boundary(ofFrame: playheadSourceFrame)) }
    }

    /// Moves the playhead to a source frame. In the Edited preview, a frame in a gap goes to
    /// the start of the next kept range.
    func scrub(toSourceFrame frame: Int64) {
        player.scrub(toFrame: activeTimeline?.compositionFrame(forSourceFrame: frame) ?? frame)
    }

    func seek(toSourceFrame frame: Int64) {
        player.seek(toFrame: activeTimeline?.compositionFrame(forSourceFrame: frame) ?? frame)
    }

    // MARK: Marks and ranges

    /// I: sets the in point. With an out point at or after it, adds the range and clears both.
    func markInAtPlayhead() {
        guard isReady else { return }
        let frame = playheadSourceFrame
        if let out = markOut, out >= frame {
            addRange(frames: frame, through: out)
        } else {
            markOut = nil
            markIn = frame
        }
    }

    /// O: sets the out point (the last kept frame). With an in point at or before it, adds the range.
    func markOutAtPlayhead() {
        guard isReady else { return }
        let frame = playheadSourceFrame
        if let markIn, frame >= markIn {
            addRange(frames: markIn, through: frame)
        } else {
            markIn = nil
            markOut = frame
        }
    }

    func clearMarks() {
        markIn = nil
        markOut = nil
    }

    func addRange(frames first: Int64, through last: Int64) {
        guard let editBounds else { return }
        var added: UUID?
        apply("Add Range") { added = $0.addRange(frames: first, through: last, in: editBounds) }
        clearMarks()
        if let added { selectedRangeID = added }
    }

    func splitAtPlayhead() {
        guard let editBounds else { return }
        let point = editBounds.boundary(ofFrame: playheadSourceFrame)
        var right: UUID?
        apply("Split Range") { right = $0.split(at: point, in: editBounds) }
        if let right { selectedRangeID = right }
    }

    func deleteSelectedRange() {
        guard let range = rangeToDelete else { return }
        deleteRange(id: range.id)
    }

    func deleteRange(id: UUID) {
        apply("Delete Range") { $0.removeRange(id: id) }
        if selectedRangeID == id { selectedRangeID = nil }
    }

    func selectRange(_ id: UUID?) {
        selectedRangeID = id.flatMap { edit.range(id: $0)?.id }
    }

    /// Selects a range and moves the playhead to its first frame.
    func showRange(_ id: UUID) {
        guard let range = edit.range(id: id), let editBounds else { return }
        selectRange(id)
        seek(toSourceFrame: editBounds.frame(atOrAfter: range.start))
    }

    /// Drags a range edge (inside a continuous edit). In the Source preview the player follows
    /// the edge: the first kept frame for a start, the last kept frame for an end.
    func moveEdge(_ edge: EditModel.Edge, ofRange id: UUID, to time: RationalTime) {
        guard let editBounds else { return }
        apply("Adjust Range") { $0.moveEdge(edge, ofRange: id, to: time, in: editBounds) }
        guard activeTimeline == nil, let range = edit.range(id: id) else { return }
        let frame = edge == .start
            ? editBounds.frame(atOrAfter: range.start)
            : editBounds.frame(atOrAfter: range.end) - 1
        player.scrub(toFrame: frame)
    }

    /// Starts trimming a range edge on the timeline: one undo step for the whole drag.
    func beginRangeDrag(_ edge: EditModel.Edge, ofRange id: UUID) {
        guard isReady, edit.range(id: id) != nil else { return }
        rangeDrag = (id, edge)
        beginContinuousEdit()
        if activeTimeline == nil { player.beginScrubbing() }
    }

    func dragRangeEdge(to time: RationalTime) {
        guard let rangeDrag else { return }
        moveEdge(rangeDrag.edge, ofRange: rangeDrag.id, to: time)
    }

    func endRangeDrag() {
        guard rangeDrag != nil else { return }
        rangeDrag = nil
        if activeTimeline == nil { player.endScrubbing() }
        endContinuousEdit("Adjust Range")
    }

    // MARK: Audio

    func setMasterGain(_ gain: Decibels) {
        apply("Change Master Gain") { $0.setMasterGain(gain) }
    }

    func setGain(_ gain: Decibels, ofRange id: UUID) {
        apply("Change Range Gain") { $0.setGain(gain, ofRange: id) }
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
        if let id = selectedRangeID, edit.range(id: id) == nil { selectedRangeID = nil }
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

    /// Ends a drag: one undo step for the whole gesture, and the Edited preview catches up.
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
        if let id = selectedRangeID, edit.range(id: id) == nil { selectedRangeID = nil }
        editDidChange()
    }

    // MARK: Preview mode

    var canPreviewEdited: Bool { isReady && !edit.isEmpty }

    func setPreviewMode(_ mode: PreviewMode) {
        guard isReady, mode != previewMode, mode == .source || !edit.isEmpty else { return }
        previewMode = mode
        editedPreviewError = nil
        reloadPreview()
    }

    func togglePreviewMode() {
        setPreviewMode(previewMode == .source ? .edited : .source)
    }

    /// Keeps the Edited preview in step with the edit: new gains and fades reach the tap at
    /// once; new range timing rebuilds the composition (after a drag ends).
    func editDidChange() {
        guard isReady else { return }
        session?.editorEditDidChange(self)
        if previewMode == .edited, edit.isEmpty {
            previewMode = .source
            reloadPreview()
            return
        }
        guard previewMode == .edited else { return }
        // A build in progress applies the current gains when it finishes, and rebuilds if the
        // ranges moved meanwhile.
        if previewTask != nil { return }
        if let activeTimeline, Self.layout(of: edit) == activeTimeline.segments.map(Self.Span.init) {
            gainTap.update(activeTimeline.envelope(for: edit))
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

    /// Loads the preview for the current mode, keeping the playhead's source frame and playback.
    func reloadPreview() {
        guard isReady, let editBounds, let previewBuilder else { return }
        previewGeneration += 1
        let generation = previewGeneration
        previewTask?.cancel()
        previewTask = nil
        guard previewMode == .edited else {
            guard activeTimeline != nil else { return }
            loadSourcePreview(startFrame: liveSourceFrame, rate: player.rate, preservingScrub: true)
            return
        }
        let timeline = EditedTimeline(edit: edit, bounds: editBounds)
        let layout = Self.layout(of: edit)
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
                player.load(
                    item, grid: timeline.grid, duration: timeline.duration,
                    startFrame: timeline.compositionFrame(forSourceFrame: sourceFrame), preservingScrub: true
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

    private var liveSourceFrame: Int64 {
        activeTimeline?.sourceFrame(forCompositionFrame: player.liveFrame) ?? player.liveFrame
    }

    /// The Edited preview couldn't be built or played: back to the source, with the reason.
    func editedPreviewFailed(_ message: String, at sourceFrame: Int64) {
        previewMode = .source
        editedPreviewError = message
        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
        loadSourcePreview(startFrame: sourceFrame, rate: 0)
    }

    /// The preview file, with the meter tap on the same audio track used by Edited playback.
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
        ) { [weak item] in
            if let item, let audioID {
                for track in item.tracks where track.assetTrack?.mediaType == .audio {
                    track.isEnabled = track.assetTrack?.trackID == audioID
                }
            }
            onReady?()
        }
        if rate != 0 { player.resume(rate: rate) }
    }

    // MARK: Lifecycle

    func prepareEditing(for media: IngestedMedia, builder: EditedPreviewBuilder, preservingEdit: Bool) {
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        if preservingEdit {
            edit.normalize(in: bounds)
            if let selectedRangeID, edit.range(id: selectedRangeID) == nil { self.selectedRangeID = nil }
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
        previewMode = .source
        activeTimeline = nil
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
        selectedRangeID = nil
        clearMarks()
        editBounds = nil
    }
}
