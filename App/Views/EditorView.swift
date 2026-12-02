import AppKit
import SwiftUI
import VidClipXCore

/// Editor keyboard commands (spec §4.4), available while the editor has focus.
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
        default: break
        }
        switch characters.lowercased() {
        case "j": return .shuttleReverse
        case "k": return .stop
        case "l": return .shuttleForward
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

/// The editor area: empty state, ingest progress, a failure, or the player, transport and timeline.
struct EditorView: View {
    @Environment(EditorModel.self) private var editor
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            switch editor.state {
            case .empty:
                EmptyEditorView { editor.showOpenPanel() }
            case let .opening(opening):
                IngestProgressView(opening: opening) { editor.cancelOpening() }
            case let .failed(failure):
                OpenFailureView(failure: failure, retry: { editor.retry() }, close: { editor.close() })
            case let .ready(media):
                ReadyEditorView(media: media)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress { press in
            guard let command = TransportCommand.command(key: press.key, characters: press.characters, modifiers: press.modifiers)
            else { return .ignored }
            return editor.perform(command) ? .handled : .ignored
        }
        .onChange(of: editor.focusRequest) { isFocused = true }
    }
}

private struct ReadyEditorView: View {
    let media: IngestedMedia
    @Environment(EditorModel.self) private var editor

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
            .frame(minHeight: 200)
            .contentShape(Rectangle())
            .onTapGesture { editor.requestFocus() }
            Divider()
            TransportBar(media: media)
            Divider()
            if let content = editor.timelineContent {
                TimelinePane(content: content)
                    .frame(height: 158)
            }
        }
    }
}

private struct TimelinePane: View {
    let content: TimelineContent
    @Environment(EditorModel.self) private var editor

    var body: some View {
        let player = editor.player
        TimelineView(
            content: content,
            thumbnails: editor.thumbnails,
            waveform: editor.waveform,
            waveformLoaded: editor.waveformLoaded,
            playheadFrame: player.currentFrame,
            isPlaying: player.isPlaying,
            zoomRequest: editor.zoomRequest,
            onCommand: { editor.perform($0) }
        ) { scrub in
            switch scrub {
            case .began:
                player.beginScrubbing()
            case let .moved(frame):
                player.scrub(toFrame: frame)
            case .ended:
                player.endScrubbing()
            }
        }
    }
}

private struct TransportBar: View {
    let media: IngestedMedia
    @Environment(EditorModel.self) private var editor

    var body: some View {
        let player = editor.player
        HStack(spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(MediaFormatting.timecode(frame: player.currentFrame, rate: player.grid.rate))
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Playhead")
                    .accessibilityValue(MediaFormatting.timecode(frame: player.currentFrame, rate: player.grid.rate))
                    .help("Playhead (hours:minutes:seconds:frames)")
                Text("/ " + MediaFormatting.timecode(frame: player.lastFrame, rate: player.grid.rate))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .help("Last frame")
            }
            .lineLimit(1)
            .fixedSize()

            Spacer(minLength: 8)

            Group {
                Button("Go to Start", systemImage: "backward.end.fill") { player.goToStart() }
                    .help("Go to start (Home)")
                Button("Back One Frame", systemImage: "chevron.left") { player.step(frames: -1) }
                    .help("Back one frame (←); ⇧← goes back one second")
                Button(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    player.togglePlayPause()
                }
                .help("Play or pause (Space); J, K and L shuttle")
                .font(.title2)
                Button("Forward One Frame", systemImage: "chevron.right") { player.step(frames: 1) }
                    .help("Forward one frame (→); ⇧→ goes forward one second")
                Button("Go to End", systemImage: "forward.end.fill") { player.goToEnd() }
                    .help("Go to end (End)")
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

private struct EmptyEditorView: View {
    let open: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Video Open", systemImage: "film")
        } description: {
            Text("Open a video with File → Open (⌘O), drop one on the window, or pick a download in the Library. Paste a URL above to download one.")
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
