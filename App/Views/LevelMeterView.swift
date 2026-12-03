import SwiftUI
import VidClipXCore

/// Output level (spec §4.6): left and right peak bars on a −60…+6 dBFS scale, green below
/// −12 dB, yellow to 0 dB and red above (clipping). Redraws while playing and for a few
/// seconds after, so the level falls back to silence.
struct LevelMeterView: View {
    let meter: LevelMeter
    let isActive: Bool
    @State private var isAnimating = false

    static let floor: Double = -60
    static let ceiling: Double = 6

    var body: some View {
        SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isAnimating)) { _ in
            let reading = meter.reading()
            Canvas { context, size in
                let gap: CGFloat = 2
                let barHeight = (size.height - gap) / 2
                for (index, level) in [reading.left, reading.right].enumerated() {
                    let rect = CGRect(x: 0, y: CGFloat(index) * (barHeight + gap), width: size.width, height: barHeight)
                    Self.draw(level: Double(level), in: rect, context: &context)
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Output level")
            .accessibilityValue(Self.label(for: Double(max(reading.left, reading.right))))
        }
        .help("Output level, after gain (dBFS). Red means the output is clipping.")
        .task(id: isActive) {
            if isActive {
                isAnimating = true
            } else {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { isAnimating = false }
            }
        }
    }

    /// 0…1 across the meter for a linear peak.
    static func position(for level: Double) -> Double {
        let decibels = Decibels(linear: level).value
        guard decibels.isFinite else { return 0 }
        return min(1, max(0, (decibels - floor) / (ceiling - floor)))
    }

    static func label(for level: Double) -> String {
        let decibels = Decibels(linear: level)
        return decibels.value < floor ? "Silent" : decibels.description
    }

    private static func draw(level: Double, in rect: CGRect, context: inout GraphicsContext) {
        context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(.secondary.opacity(0.2)))
        let filled = rect.width * position(for: level)
        guard filled > 0 else { return }
        let zones: [(upTo: Double, color: Color)] = [(-12, .green), (0, .yellow), (ceiling, .red)]
        var start = rect.minX
        for zone in zones {
            let zoneEnd = rect.minX + rect.width * (zone.upTo - floor) / (ceiling - floor)
            let end = min(zoneEnd, rect.minX + filled)
            if end > start {
                context.fill(Path(CGRect(x: start, y: rect.minY, width: end - start, height: rect.height)), with: .color(zone.color))
            }
            start = max(start, zoneEnd)
            if start >= rect.minX + filled { break }
        }
        // 0 dBFS tick.
        let zero = rect.minX + rect.width * (0 - floor) / (ceiling - floor)
        context.fill(Path(CGRect(x: zero, y: rect.minY, width: 1, height: rect.height)), with: .color(.primary.opacity(0.5)))
    }
}

/// Above the picture: which preview is playing, and why the Edited preview fell back.
struct PreviewModeBanner: View {
    @Environment(EditorModel.self) private var editor

    var body: some View {
        Group {
            if let error = editor.editedPreviewError {
                Label("Edited preview unavailable: \(error)", systemImage: "exclamationmark.triangle")
                    .lineLimit(2)
            } else if editor.previewMode == .edited {
                if let timeline = editor.activeTimeline {
                    let count = timeline.segments.count
                    let length = MediaFormatting.timecode(frame: timeline.frameCount, rate: timeline.grid.rate)
                    Label("Edited preview · \(count) \(count == 1 ? "range" : "ranges") · \(length)", systemImage: "scissors")
                } else {
                    Label("Building edited preview…", systemImage: "hourglass")
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .padding(8)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .opacity(editor.previewMode == .edited || editor.editedPreviewError != nil ? 1 : 0)
    }
}
