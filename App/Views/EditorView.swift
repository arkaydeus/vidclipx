import AppKit
import SwiftUI
import VidClipXCore

/// Editor keyboard commands (spec §4.4–4.5), available while the editor has focus.
enum TransportCommand: Equatable {
    case togglePlayback
    case shuttleReverse
    case stop
    case shuttleForward
    case stepFrames(Int64)
    case stepSeconds(Int64)
    case goToStart
    case goToEnd
    case zoomIn
    case zoomOut
    /// I and O: together they cut out a section and select it.
    case markIn
    case markOut
    /// Escape: forget a pending in or out point.
    case clearMarks
    /// ⌘B (a menu shortcut) and the Scissors button.
    case splitAtPlayhead
    /// Delete or forward delete: the selected sections (or the one under the playhead).
    case deleteRange

    var usesPlayback: Bool {
        switch self {
        case .togglePlayback, .shuttleReverse, .stop, .shuttleForward, .stepFrames, .stepSeconds, .goToStart, .goToEnd:
            true
        default:
            false
        }
    }

    static func command(key: KeyEquivalent, characters: String, modifiers: EventModifiers) -> TransportCommand? {
        if modifiers.contains(.command) {
            guard !modifiers.contains(.control), !modifiers.contains(.option) else { return nil }
            switch characters {
            case "=", "+": return .zoomIn
            case "-", "_": return .zoomOut
            default: return nil
            }
        }
        guard !modifiers.contains(.option), !modifiers.contains(.control) else { return nil }
        let shift = modifiers.contains(.shift)
        switch key {
        case .space: return .togglePlayback
        case .leftArrow: return shift ? .stepSeconds(-1) : .stepFrames(-1)
        case .rightArrow: return shift ? .stepSeconds(1) : .stepFrames(1)
        case .home: return .goToStart
        case .end: return .goToEnd
        case .escape: return shift ? nil : .clearMarks
        case .delete, .deleteForward: return shift ? nil : .deleteRange
        default: break
        }
        switch characters.lowercased() {
        case "j": return .shuttleReverse
        case "k": return .stop
        case "l": return .shuttleForward
        case "i": return .markIn
        case "o": return .markOut
        default: return nil
        }
    }

    /// The same mapping for key events that reach the AppKit player and timeline views.
    static func command(for event: NSEvent) -> TransportCommand? {
        guard event.type == .keyDown else { return nil }
        let key: KeyEquivalent = switch event.specialKey {
        case .leftArrow?: .leftArrow
        case .rightArrow?: .rightArrow
        case .home?: .home
        case .end?: .end
        case .delete?, .backspace?: .delete
        case .deleteForward?: .deleteForward
        default: KeyEquivalent(event.charactersIgnoringModifiers?.first ?? "\0")
        }
        var modifiers: EventModifiers = []
        let flags = event.modifierFlags
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        let characters = flags.contains(.command) ? event.charactersIgnoringModifiers ?? "" : event.characters ?? ""
        return command(key: key, characters: characters, modifiers: modifiers)
    }
}

/// The editor area: empty state, ingest progress, a failure, or the player, transport, edit bar
/// and timeline.
struct EditorView: View {
    @Environment(EditorModel.self) private var editor
    @Environment(ProjectModel.self) private var projects

    var body: some View {
        Group {
            switch editor.state {
            case .empty:
                EmptyEditorView(projects: projects)
            case let .opening(opening):
                IngestProgressView(opening: opening) { editor.cancelOpening() }
            case let .failed(failure):
                OpenFailureView(failure: failure, retry: { editor.retry() }, close: { editor.close() })
            case let .ready(media):
                ReadyEditorView(media: media)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            editor.replacementFailure.map { "Couldn’t Open “\($0.url.lastPathComponent)”" } ?? "",
            isPresented: Binding(
                get: { editor.replacementFailure != nil },
                set: { if !$0 { editor.dismissReplacementFailure() } }
            ),
            presenting: editor.replacementFailure
        ) { _ in
            Button("Try Again") { editor.retry() }
            Button("Keep Editing", role: .cancel) { editor.dismissReplacementFailure() }
        } message: { failure in
            Text(failure.message)
        }
    }
}

private struct ReadyEditorView: View {
    let media: IngestedMedia
    @Environment(EditorModel.self) private var editor
    @FocusState private var isPlayerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if media.info.video != nil {
                    PlayerSurface(player: editor.player.player, onCommand: { editor.perform($0) })
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 64))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Audio only")
                }
            }
            // Leaves room at the window's minimum height for the edit bar when it wraps.
            .frame(minHeight: 140)
            .contentShape(Rectangle())
            .onTapGesture { editor.requestFocus() }
            // Keep shortcut handling on the player. The timeline has its own key handler and
            // the edit bar's controls get normal keyboard input.
            .focusable()
            .focused($isPlayerFocused)
            .focusEffectDisabled()
            .onKeyPress { press in
                guard let command = TransportCommand.command(key: press.key, characters: press.characters, modifiers: press.modifiers)
                else { return .ignored }
                return editor.perform(command) ? .handled : .ignored
            }
            .onChange(of: editor.focusRequest, initial: true) { _, request in
                if request > 0 { isPlayerFocused = true }
            }
            .overlay(alignment: .top) { PreviewStatusBanner() }
            Divider()
            TransportBar(media: media)
            Divider()
            EditBar(media: media)
            Divider()
            if let content = editor.timelineContent {
                TimelinePane(content: content)
                    .frame(height: 174)
            }
        }
    }
}

private struct TimelinePane: View {
    let content: TimelineContent
    @Environment(EditorModel.self) private var editor

    var body: some View {
        let player = editor.player
        let layout = editor.layout
        TimelineView(
            content: content,
            thumbnails: editor.thumbnails,
            waveform: editor.waveform,
            waveformLoaded: editor.waveformLoaded,
            playheadFrame: editor.playheadFrame,
            isPlaying: player.isPlaying,
            zoomRequest: editor.zoomRequest,
            editState: TimelineEditState(
                layout: layout, selectedRangeIDs: editor.selectedRangeIDs,
                markIn: editor.markIn.flatMap { layout?.editedFrame(forSourceFrame: $0) },
                markOut: editor.markOut.flatMap { layout?.editedFrame(forSourceFrame: $0) }
            ),
            onCommand: { editor.perform($0) },
            onSelectRange: { editor.selectRange($0) },
            onShowRange: { editor.showRange($0) },
            onRangeDrag: { drag in
                switch drag {
                case let .began(id, edge):
                    editor.selectRange(id)
                    editor.beginRangeDrag(edge, ofRange: id)
                case let .moved(delta):
                    editor.dragRangeEdge(by: delta)
                case .ended:
                    editor.endRangeDrag()
                }
            }
        ) { scrub in
            switch scrub {
            case .began:
                if editor.canUseTransport { player.beginScrubbing() }
            case let .moved(frame):
                editor.scrub(toEditedFrame: frame)
            case .ended:
                if editor.canUseTransport { player.endScrubbing() }
            }
        }
    }
}

private struct TransportBar: View {
    let media: IngestedMedia
    @Environment(EditorModel.self) private var editor

    var body: some View {
        let player = editor.player
        let rate = editor.editBounds?.grid.rate ?? player.grid.rate
        let layout = editor.layout
        let isEmpty = editor.edit.isEmpty
        let editedFrame = editor.playheadFrame
        let sourceFrame = editor.playheadSourceFrame
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(isEmpty ? "--:--:--:--" : MediaFormatting.timecode(frame: editedFrame, rate: rate))
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel("Playhead")
                        .accessibilityValue(MediaFormatting.timecode(frame: editedFrame, rate: rate))
                        .help("Playhead in the edited clip (hours:minutes:seconds:frames)")
                    Text("/ " + MediaFormatting.timecode(frame: layout?.lastFrame ?? 0, rate: rate))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .help("Last frame of the edited clip")
                }
                Text(isEmpty ? "No sections" : "Source " + MediaFormatting.timecode(frame: sourceFrame, rate: rate))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Source timecode")
                    .accessibilityValue(MediaFormatting.timecode(frame: sourceFrame, rate: rate))
                    .help("The same frame in the original video")
            }
            .lineLimit(1)
            .fixedSize()

            Spacer(minLength: 8)

            Group {
                Button("Go to Start", systemImage: "backward.end.fill") { editor.perform(.goToStart) }
                    .help("Go to start (Home)")
                Button("Back One Frame", systemImage: "chevron.left") { editor.perform(.stepFrames(-1)) }
                    .help("Back one frame (←); ⇧← goes back one second")
                Button(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    editor.perform(.togglePlayback)
                }
                .help("Play or pause (Space); J, K and L shuttle")
                .font(.title2)
                Button("Forward One Frame", systemImage: "chevron.right") { editor.perform(.stepFrames(1)) }
                    .help("Forward one frame (→); ⇧→ goes forward one second")
                Button("Go to End", systemImage: "forward.end.fill") { editor.perform(.goToEnd) }
                    .help("Go to end (End)")
            }
            .disabled(!editor.canUseTransport)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .focusable(false)

            HStack(spacing: 10) {
                Button("Split at Playhead", systemImage: "scissors") { editor.splitAtPlayhead() }
                    .help("Split at Playhead (⌘B)")
                    .disabled(!editor.canSplitAtPlayhead)
                Button("Delete Section", systemImage: "trash") { editor.deleteSelectedRange() }
                    .help("Delete Section (⌫ Delete)")
                    .disabled(!editor.canDeleteRange)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .focusable(false)

            Text(rateLabel(player.rate))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
                .accessibilityLabel("Playback speed \(rateLabel(player.rate))")

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { editor.zoom(.zoomOut) }
                    .help("Zoom out the timeline (⌘−)")
                Button("Zoom In", systemImage: "plus.magnifyingglass") { editor.zoom(.zoomIn) }
                    .help("Zoom in the timeline (⌘+)")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .focusable(false)

            Image(systemName: media.plan.kind == .direct ? "checkmark.seal" : "bolt.horizontal")
                .foregroundStyle(.secondary)
                .help(previewHelp)
                .accessibilityLabel(media.plan.displayName)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func rateLabel(_ rate: Float) -> String {
        guard rate != 0 else { return "" }
        let magnitude = abs(rate)
        let text = magnitude == magnitude.rounded() ? String(Int(magnitude)) : String(format: "%.1f", magnitude)
        return (rate < 0 ? "−" : "") + text + "×"
    }

    private var previewHelp: String {
        switch media.plan.kind {
        case .direct: "Previewing the original file."
        case .remux: "Previewing a lossless MP4 remux from VidClipX’s cache. Export reads the original."
        case .proxy: "Previewing a VideoToolbox H.264 proxy from VidClipX’s cache. Export reads the original."
        }
    }
}

struct EmptyEditorView: View {
    let open: () -> Void

    init(projects: ProjectModel) {
        open = projects.showOpenPanel
    }

    var body: some View {
        ContentUnavailableView {
            Label("Nothing Open", systemImage: "film")
        } description: {
            Text("Open a media file or project, drop it on the window, or choose one from the Library. Paste a URL above to download a video.")
        } actions: {
            Button("Open…", action: open)
        }
    }
}

private struct IngestProgressView: View {
    let opening: EditorModel.Opening
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text(opening.url.lastPathComponent)
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let fraction = opening.progress?.fraction {
                ProgressView(value: fraction)
                    .frame(width: 320)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .frame(width: 320)
            }
            HStack(spacing: 6) {
                Text(opening.isCancelling ? "Cancelling…" : opening.progress?.stageDescription ?? "Opening…")
                if let fraction = opening.progress?.fraction, !opening.isCancelling {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit()
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            Button("Cancel", role: .cancel, action: cancel)
                .disabled(opening.isCancelling)
                .keyboardShortcut(.cancelAction)
        }
        .padding(40)
        .accessibilityElement(children: .contain)
    }
}

private struct OpenFailureView: View {
    let failure: EditorModel.Failure
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Couldn’t Open “\(failure.url.lastPathComponent)”", systemImage: "exclamationmark.triangle")
        } description: {
            Text(failure.message)
                .textSelection(.enabled)
        } actions: {
            HStack {
                Button("Try Again", action: retry)
                Button("Close", action: close)
            }
        }
    }
}
