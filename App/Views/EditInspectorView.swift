import SwiftUI
import VidClipXCore

/// Inspector sections for the edit (spec §7): master gain and meter, the section list, and the
/// selected section's gain and fades.
struct EditInspectorSections: View {
    let media: IngestedMedia
    @Environment(EditorModel.self) private var editor

    var body: some View {
        RangesSection()
        if let range = editor.selectedRange, let index = editor.edit.ranges.firstIndex(where: { $0.id == range.id }) {
            RangeDetailSection(range: range, number: index + 1, hasAudio: media.info.audio != nil)
        } else if editor.selectedRangeIDs.count > 1 {
            Section("\(editor.selectedRangeIDs.count) Sections Selected") {
                Button("Delete Sections", systemImage: "trash", role: .destructive) { editor.deleteSelectedRange() }
            }
        }
        if media.info.audio != nil {
            AudioSection()
        }
    }
}

private struct RangesSection: View {
    @Environment(EditorModel.self) private var editor

    var body: some View {
        Section {
            HStack(spacing: 6) {
                Button("Mark In", systemImage: "chevron.left.to.line") { editor.markInAtPlayhead() }
                    .help("Set the in point at the playhead (I). With an out point, cuts there and selects the section between.")
                    .disabled(editor.edit.isEmpty)
                Button("Mark Out", systemImage: "chevron.right.to.line") { editor.markOutAtPlayhead() }
                    .help("Set the out point at the playhead (O). With an in point, cuts there and selects the section between.")
                    .disabled(editor.edit.isEmpty)
                Button("Split", systemImage: "scissors") { editor.splitAtPlayhead() }
                    .help("Split at Playhead (⌘B)")
                    .disabled(!editor.canSplitAtPlayhead)
                Button("Delete", systemImage: "trash") { editor.deleteSelectedRange() }
                    .help("Delete Section (⌫ Delete)")
                    .disabled(!editor.canDeleteRange)
            }
            .labelStyle(.iconOnly)
            .controlSize(.small)

            if let markIn = editor.markIn {
                MarkHint(text: "In at \(timecode(markIn)) — press O at the section’s last frame")
            } else if let markOut = editor.markOut {
                MarkHint(text: "Out at \(timecode(markOut)) — press I at the section’s first frame")
            }

            if editor.edit.ranges.isEmpty {
                Text("All sections deleted. Undo (⌘Z) to restore them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(editor.edit.ranges.enumerated()), id: \.element.id) { index, range in
                    RangeRow(number: index + 1, range: range, isSelected: editor.selectedRangeIDs.contains(range.id))
                        .contentShape(Rectangle())
                        .onTapGesture { editor.showRange(range.id) }
                        .contextMenu {
                            Button("Delete Section", role: .destructive) { editor.deleteRange(id: range.id) }
                        }
                }
            }
        } header: {
            HStack {
                Text("Sections")
                Spacer()
                if let bounds = editor.editBounds, !editor.edit.isEmpty {
                    Text("Total " + MediaFormatting.timecode(frame: totalFrames(bounds), rate: bounds.grid.rate))
                        .monospacedDigit()
                        .help("Length of the edited clip")
                }
            }
        }
    }

    private func timecode(_ frame: Int64) -> String {
        MediaFormatting.timecode(frame: frame, rate: editor.editBounds?.grid.rate ?? editor.player.grid.rate)
    }

    private func totalFrames(_ bounds: EditBounds) -> Int64 {
        editor.edit.ranges.reduce(0) { $0 + bounds.frame(atOrAfter: $1.end) - bounds.frame(atOrAfter: $1.start) }
    }
}

private struct MarkHint: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "bookmark.fill")
            .font(.callout)
            .foregroundStyle(.yellow)
            .labelStyle(.titleAndIcon)
    }
}

private struct RangeRow: View {
    let number: Int
    let range: KeepRange
    let isSelected: Bool
    @Environment(EditorModel.self) private var editor

    var body: some View {
        let bounds = editor.editBounds
        let first = bounds?.frame(atOrAfter: range.start) ?? 0
        let end = bounds?.frame(atOrAfter: range.end) ?? 0
        let rate = bounds?.grid.rate ?? editor.player.grid.rate
        HStack(spacing: 8) {
            Text("\(number)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 18, minHeight: 18)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 1) {
                Text(MediaFormatting.timecode(frame: first, rate: rate) + " – " + MediaFormatting.timecode(frame: max(first, end - 1), rate: rate))
                    .font(.system(.callout, design: .monospaced))
                HStack(spacing: 6) {
                    Text(MediaFormatting.timecode(frame: end - first, rate: rate))
                    if range.gain != .unity { Label(range.gain.description, systemImage: "speaker.wave.2") }
                    if range.fadeIn != nil || range.fadeOut != nil { Label("Custom fades", systemImage: "waveform.path") }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(isSelected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct RangeDetailSection: View {
    let range: KeepRange
    let number: Int
    let hasAudio: Bool
    @Environment(EditorModel.self) private var editor

    var body: some View {
        Section("Section \(number)") {
            if hasAudio {
                GainControl(title: "Gain", gain: range.gain, floor: -40) { gain in
                    editor.setGain(gain, ofRange: range.id)
                }
                FadeControl(title: "Fade in", edge: .start, range: range)
                FadeControl(title: "Fade out", edge: .end, range: range)
            }
            Button("Delete Section", systemImage: "trash", role: .destructive) { editor.deleteRange(id: range.id) }
        }
    }
}

private struct AudioSection: View {
    @Environment(EditorModel.self) private var editor
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsView.tabKey) private var settingsTab = SettingsView.Tab.downloads

    var body: some View {
        Section("Audio") {
            GainControl(title: "Master gain", gain: editor.edit.masterGain, floor: -60) { editor.setMasterGain($0) }
            LabeledContent("Level") {
                LevelMeterView(meter: editor.gainTap.meter, isActive: editor.player.isPlaying)
                    .frame(height: 12)
            }
            LabeledContent("Edge fades") {
                HStack {
                    // The edit's own default: Settings, or the value a restored project was saved with.
                    Text("\(Int((editor.edit.defaultFade.seconds * 1000).rounded())) ms")
                        .monospacedDigit()
                    Button("Change…") {
                        settingsTab = .editing
                        openSettings()
                    }
                    .controlSize(.small)
                }
            }
            Text("Gain and fades apply to playback and export.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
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
                .accessibilityLabel(title)
                .accessibilityValue(gain.description)
                Text(gain.description)
                    .font(.callout.monospacedDigit())
                    .frame(width: 62, alignment: .trailing)
                Stepper(title, onIncrement: { step(by: 0.5) }, onDecrement: { step(by: -0.5) })
                    .labelsHidden()
            }
            .contextMenu {
                Button("Reset to 0 dB") { onChange(.unity) }
                Button("Mute (−∞ dB)") { onChange(.silence) }
            }
        }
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
        .help(effective < (override ?? editor.edit.defaultFade)
            ? "Limited to \(Self.milliseconds(effective)) ms: a fade can use at most half the section."
            : "")
    }

    static func milliseconds(_ time: RationalTime) -> Int { Int((time.seconds * 1000).rounded()) }

    static func length(ms: Int) -> RationalTime {
        RationalTime(value: Int64(min(max(0, ms), Int(EditModel.maximumFade.seconds * 1000))), timescale: 1000)
    }
}
