import SwiftUI
import VidClipXCore

/// The edit bar between the transport and the timeline (spec §7): master gain and the level
/// meter, the selected section's gain and fades (or the selection count and Delete), and the I/O
/// mark hint. It uses the widest arrangement that fits on one row and wraps when even the compact
/// one doesn't, so it never scrolls or clips.
struct EditBar: View {
    let media: IngestedMedia
    @Environment(EditorModel.self) private var editor

    var body: some View {
        let hasAudio = media.info.audio != nil
        ViewThatFits(in: .horizontal) {
            row(hasAudio: hasAudio, masterCompact: false, fadesInline: true)
            row(hasAudio: hasAudio, masterCompact: true, fadesInline: true)
            row(hasAudio: hasAudio, masterCompact: true, fadesInline: false)
            EditBarLayout { items(hasAudio: hasAudio, masterCompact: true, fadesInline: false, separated: false) }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Edit")
    }

    private func row(hasAudio: Bool, masterCompact: Bool, fadesInline: Bool) -> some View {
        HStack(spacing: EditBarLayout.groupSpacing / 2) {
            items(hasAudio: hasAudio, masterCompact: masterCompact, fadesInline: fadesInline, separated: true)
        }
    }

    /// The groups, widest first: master audio, the selection, then the mark hint.
    @ViewBuilder private func items(hasAudio: Bool, masterCompact: Bool, fadesInline: Bool, separated: Bool) -> some View {
        if hasAudio {
            MasterAudioControls()
            EdgeFadesSetting(compact: masterCompact)
            if separated { GroupSeparator() }
        }
        SelectionControls(hasAudio: hasAudio, compact: !fadesInline)
        if let hint = markHint {
            if separated { GroupSeparator() }
            MarkHint(text: hint)
        }
    }

    private var markHint: String? {
        if let markIn = editor.markIn {
            "In at \(timecode(markIn)) — press O at the section’s last frame"
        } else if let markOut = editor.markOut {
            "Out at \(timecode(markOut)) — press I at the section’s first frame"
        } else {
            nil
        }
    }

    private func timecode(_ frame: Int64) -> String {
        MediaFormatting.timecode(frame: frame, rate: editor.editBounds?.grid.rate ?? editor.player.grid.rate)
    }
}

private struct GroupSeparator: View {
    var body: some View {
        Divider().frame(height: 16)
    }
}

/// Lays out the edit bar's groups left to right and starts a new row when the next group
/// doesn't fit. Rows are as tall as their tallest group, which is centred in the row.
struct EditBarLayout: Layout {
    static let groupSpacing: CGFloat = 20
    static let rowSpacing: CGFloat = 6

    /// Groups the items, in order, into rows no wider than `maxWidth`. An item wider than
    /// `maxWidth` gets a row of its own.
    static func rows(widths: [CGFloat], spacing: CGFloat, maxWidth: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        var start = 0
        var width: CGFloat = 0
        for (index, itemWidth) in widths.enumerated() {
            if index > start, width + spacing + itemWidth > maxWidth {
                rows.append(start..<index)
                start = index
                width = itemWidth
            } else {
                width += (index > start ? spacing : 0) + itemWidth
            }
        }
        if start < widths.count { rows.append(start..<widths.count) }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let arrangement = arrange(proposal: proposal, subviews: subviews)
        return arrangement.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(proposal: ProposedViewSize(width: bounds.width, height: nil), subviews: subviews)
        var y = bounds.minY
        for (row, height) in zip(arrangement.rows, arrangement.rowHeights) {
            var x = bounds.minX
            for index in row {
                let size = arrangement.sizes[index]
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + Self.groupSpacing
            }
            y += height + Self.rowSpacing
        }
    }

    private struct Arrangement {
        var sizes: [CGSize]
        var rows: [Range<Int>]
        var rowHeights: [CGFloat]
        var size: CGSize
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> Arrangement {
        let maxWidth = proposal.width ?? .infinity
        let itemProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(itemProposal) }
        let rows = Self.rows(widths: sizes.map(\.width), spacing: Self.groupSpacing, maxWidth: maxWidth)
        let rowHeights = rows.map { row in row.map { sizes[$0].height }.max() ?? 0 }
        let rowWidths = rows.map { row in
            row.map { sizes[$0].width }.reduce(0, +) + Self.groupSpacing * CGFloat(max(0, row.count - 1))
        }
        let height = rowHeights.reduce(0, +) + Self.rowSpacing * CGFloat(max(0, rows.count - 1))
        return Arrangement(sizes: sizes, rows: rows, rowHeights: rowHeights, size: CGSize(width: rowWidths.max() ?? 0, height: height))
    }
}

/// Master gain and the output level.
private struct MasterAudioControls: View {
    @Environment(EditorModel.self) private var editor

    var body: some View {
        HStack(spacing: 10) {
            GainControl(title: "Master gain", gain: editor.edit.masterGain, floor: -60) { editor.setMasterGain($0) }
            LevelMeterView(meter: editor.gainTap.meter, isActive: editor.player.isPlaying)
                .frame(width: 80, height: 12)
        }
        .fixedSize()
        .help("Gain and fades apply to playback and export.")
    }
}

/// The edit's default fade length and a shortcut to change it in Settings → Editing.
private struct EdgeFadesSetting: View {
    let compact: Bool
    @Environment(EditorModel.self) private var editor
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsView.tabKey) private var settingsTab = SettingsView.Tab.downloads

    var body: some View {
        // A restored project can use a different default from the current app preference.
        let length = "\(FadeControl.milliseconds(editor.edit.defaultFade)) ms"
        Group {
            if compact {
                Button("Edge fades \(length)", action: showSettings)
                    .help("Change the default edge fade in Editing Settings")
            } else {
                LabeledContent("Edge fades") {
                    HStack(spacing: 6) {
                        Text(length).monospacedDigit()
                        Button("Change…", action: showSettings)
                    }
                }
            }
        }
        .fixedSize()
    }

    private func showSettings() {
        settingsTab = .editing
        openSettings()
    }
}

/// The selected section's controls, the multi-selection count and Delete, or a placeholder.
private struct SelectionControls: View {
    let hasAudio: Bool
    let compact: Bool
    @Environment(EditorModel.self) private var editor

    var body: some View {
        if let range = editor.selectedRange, let index = editor.edit.ranges.firstIndex(where: { $0.id == range.id }) {
            SectionControls(range: range, number: index + 1, hasAudio: hasAudio, compact: compact)
        } else if editor.selectedRangeIDs.count > 1 {
            HStack(spacing: 8) {
                Text("\(editor.selectedRangeIDs.count) sections selected")
                Button("Delete Sections", systemImage: "trash", role: .destructive) { editor.deleteSelectedRange() }
                    .help("Delete Section (⌫ Delete)")
            }
            .fixedSize()
        } else {
            Text(editor.edit.isEmpty ? "No sections" : "No section selected")
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}

private struct SectionControls: View {
    let range: KeepRange
    let number: Int
    let hasAudio: Bool
    let compact: Bool
    @Environment(EditorModel.self) private var editor

    var body: some View {
        HStack(spacing: 12) {
            Text("Section \(number)")
                .font(.callout.weight(.semibold))
                .help(extent)
            if hasAudio {
                GainControl(title: "Gain", gain: range.gain, floor: -40) { gain in
                    editor.setGain(gain, ofRange: range.id)
                }
                if compact {
                    SectionFadesButton(range: range)
                } else {
                    FadeControl(title: "Fade in", edge: .start, range: range)
                    FadeControl(title: "Fade out", edge: .end, range: range)
                }
            }
        }
        .fixedSize()
    }

    /// The section's first and last frames and its length, as the section list showed them.
    private var extent: String {
        let bounds = editor.editBounds
        let rate = bounds?.grid.rate ?? editor.player.grid.rate
        let first = bounds?.frame(atOrAfter: range.start) ?? 0
        let end = bounds?.frame(atOrAfter: range.end) ?? 0
        return MediaFormatting.timecode(frame: first, rate: rate) + " – "
            + MediaFormatting.timecode(frame: max(first, end - 1), rate: rate)
            + " (" + MediaFormatting.timecode(frame: end - first, rate: rate) + ")"
    }
}

/// The fade controls in a popover, for when the edit bar is too narrow to show them inline.
private struct SectionFadesButton: View {
    let range: KeepRange
    @Environment(EditorModel.self) private var editor
    @State private var isPresented = false

    var body: some View {
        Button("Fades", systemImage: range.fadeIn != nil || range.fadeOut != nil ? "waveform.path.badge.plus" : "waveform.path") {
            isPresented.toggle()
        }
        .help("Fade in and fade out for this section")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SectionFadesPopover(rangeID: range.id)
                .environment(editor)
        }
    }
}

private struct SectionFadesPopover: View {
    let rangeID: UUID
    @Environment(EditorModel.self) private var editor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Reads the section afresh so the controls follow edits and undo.
            if let range = editor.edit.range(id: rangeID) {
                FadeControl(title: "Fade in", edge: .start, range: range)
                FadeControl(title: "Fade out", edge: .end, range: range)
            }
        }
        .padding(14)
        .fixedSize()
    }
}

private struct MarkHint: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "bookmark.fill")
            .font(.callout)
            .foregroundStyle(.yellow)
            .labelStyle(.titleAndIcon)
            // One line: the edit bar wraps whole groups, never the text inside one.
            .fixedSize()
    }
}

/// A gain slider in dB up to +12; the far left is −∞ (mute). A drag is one undo step.
struct GainControl: View {
    let title: String
    let gain: Decibels
    /// The lowest finite value; the slider's far left below it is −∞.
    let floor: Double
    let onChange: (Decibels) -> Void
    @Environment(EditorModel.self) private var editor

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { Self.sliderPosition(for: gain, floor: floor) },
                        set: { onChange(Self.sliderGain(at: $0, floor: floor)) }
                    ),
                    in: (floor - 1)...Decibels.maximum.value
                ) { editing in
                    if editing {
                        editor.beginContinuousEdit()
                    } else {
                        editor.endContinuousEdit("Change \(title)")
                    }
                }
                .frame(width: 90)
                .accessibilityLabel(title)
                .accessibilityValue(gain.description)
                Text(gain.description)
                    .font(.callout.monospacedDigit())
                    .frame(width: 58, alignment: .trailing)
                Stepper(title, onIncrement: { step(by: 0.5) }, onDecrement: { step(by: -0.5) })
                    .labelsHidden()
            }
            .contextMenu {
                Button("Reset to 0 dB") { onChange(.unity) }
                Button("Mute (−∞ dB)") { onChange(.silence) }
            }
        }
        .fixedSize()
    }

    private func step(by amount: Double) {
        onChange(Self.steppedGain(from: gain, by: amount, floor: floor))
    }

    static func sliderPosition(for gain: Decibels, floor: Double) -> Double {
        gain.isSilence ? floor - 1 : max(floor, gain.value)
    }

    static func sliderGain(at position: Double, floor: Double) -> Decibels {
        position < floor - 0.5 ? .silence : Decibels(max(floor, (position * 2).rounded() / 2)).clampedToEditorRange
    }

    static func steppedGain(from gain: Decibels, by amount: Double, floor: Double) -> Decibels {
        if gain.isSilence { return amount > 0 ? Decibels(floor) : .silence }
        let next = gain.value + amount
        return next < floor ? .silence : Decibels(next).clampedToEditorRange
    }
}

/// A fade length: the Settings default, or this section's own length in milliseconds.
struct FadeControl: View {
    let title: String
    let edge: EditModel.Edge
    let range: KeepRange
    @Environment(EditorModel.self) private var editor

    static func customLength(enabled: Bool, defaultFade: RationalTime) -> RationalTime? {
        enabled ? defaultFade : nil
    }

    var body: some View {
        let override = edge == .start ? range.fadeIn : range.fadeOut
        let effective = edge == .start ? editor.edit.effectiveFadeIn(of: range) : editor.edit.effectiveFadeOut(of: range)
        LabeledContent(title) {
            HStack(spacing: 6) {
                Toggle("Custom", isOn: Binding(
                    get: { override != nil },
                    set: { enabled in
                        editor.setFade(edge, ofRange: range.id, to: Self.customLength(
                            enabled: enabled, defaultFade: editor.edit.defaultFade
                        ))
                    }
                ))
                .toggleStyle(.checkbox)
                .help("Use a fade length for this edge instead of the default from Settings")
                if let override {
                    TextField(title, value: Binding(
                        get: { Self.milliseconds(override) },
                        set: { editor.setFade(edge, ofRange: range.id, to: Self.length(ms: $0)) }
                    ), format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 52)
                    Stepper(title, value: Binding(
                        get: { Self.milliseconds(override) },
                        set: { editor.setFade(edge, ofRange: range.id, to: Self.length(ms: $0)) }
                    ), in: 0...Int(EditModel.maximumFade.seconds * 1000), step: 5)
                    .labelsHidden()
                    Text("ms")
                } else {
                    Text("Default (\(Self.milliseconds(editor.edit.defaultFade)) ms)")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
        .help(effective < (override ?? editor.edit.defaultFade)
            ? "Limited to \(Self.milliseconds(effective)) ms: a fade can use at most half the section."
            : "")
    }

    static func milliseconds(_ time: RationalTime) -> Int { Int((time.seconds * 1000).rounded()) }

    static func length(ms: Int) -> RationalTime {
        RationalTime(value: Int64(min(max(0, ms), Int(EditModel.maximumFade.seconds * 1000))), timescale: 1000)
    }
}
