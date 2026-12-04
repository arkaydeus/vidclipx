import AppKit
import SwiftUI
import VidClipXCore

/// The inspector: details of the open source (spec §7). Source and Video are stacked when both
/// fit the panel's height; otherwise a Source | Video picker shows one at a time. Editing
/// controls live in the edit bar under the video.
struct InspectorView: View {
    @Environment(EditorModel.self) private var editor
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let media = editor.media {
            InspectorDetails(media: media, item: library.item(for: media.source))
        } else {
            ContentUnavailableView("No Source", systemImage: "info.circle", description: Text("Details of the open video appear here."))
        }
    }
}

/// The inspector's two kinds of details.
enum InspectorTab: String, CaseIterable, Identifiable {
    case source
    case video

    var id: Self { self }

    var title: String {
        switch self {
        case .source: "Source"
        case .video: "Video"
        }
    }

    /// The tab chosen last, kept while the app runs.
    @MainActor static var remembered = InspectorTab.source
}

enum InspectorLayout {
    /// Whether Source and Video, laid out one above the other at `contentHeight`, fit in
    /// `availableHeight`. Before both are measured the details are stacked, so the panel doesn't
    /// flash the picker.
    static func isStacked(contentHeight: CGFloat, availableHeight: CGFloat) -> Bool {
        guard contentHeight > 0, availableHeight > 0 else { return true }
        return contentHeight <= availableHeight + 0.5
    }
}

private struct InspectorDetails: View {
    private static let padding: CGFloat = 12

    let media: IngestedMedia
    let item: LibraryVideo?
    @State private var availableHeight: CGFloat = 0
    @State private var stackedHeight: CGFloat = 0
    @State private var tab = InspectorTab.remembered

    var body: some View {
        let isStacked = InspectorLayout.isStacked(contentHeight: stackedHeight, availableHeight: availableHeight)
        VStack(spacing: 0) {
            if !isStacked {
                Picker("Details", selection: $tab) {
                    ForEach(InspectorTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding([.horizontal, .top], Self.padding)
            }
            ScrollView {
                Group {
                    if isStacked {
                        stacked
                    } else {
                        switch tab {
                        case .source: SourceDetails(media: media, item: item)
                        case .video: StreamDetails(media: media)
                        }
                    }
                }
                .padding(Self.padding)
            }
            // Scrolls with the trackpad or wheel, but never shows a scroll bar.
            .scrollIndicators(.never)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { availableHeight = $0 }
        .background {
            // Measures the stacked details at the panel's width, whichever layout is showing.
            stacked
                .padding(Self.padding)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stackedHeight = $0 }
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: tab) { _, tab in InspectorTab.remembered = tab }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 14) {
            SourceDetails(media: media, item: item)
            StreamDetails(media: media)
        }
    }
}

private struct SourceDetails: View {
    let media: IngestedMedia
    let item: LibraryVideo?

    var body: some View {
        DetailGroup("Source") {
            if let item {
                LabeledContent("Title") { Text(item.title).textSelection(.enabled) }
                if let uploader = item.uploader { LabeledContent("Uploader", value: uploader) }
            }
            LabeledContent("File") { Text(media.source.lastPathComponent).textSelection(.enabled) }
            LabeledContent("Size", value: media.record.fingerprint.size.formatted(.byteCount(style: .file)))
            if let duration = MediaFormatting.clock(media.duration?.seconds, includesMilliseconds: true) {
                LabeledContent("Duration", value: duration)
            }
            LabeledContent("Preview", value: media.plan.displayName)
            // Side by side when they fit, otherwise one above the other.
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading, spacing: 6) { actions }
            }
            .controlSize(.small)
        }
    }
}

private extension SourceDetails {
    @ViewBuilder var actions: some View {
        Button("Show in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([media.source])
        }
        .fixedSize()
        if let page = item?.webpageURL {
            Link(destination: page) { Label("Original Page", systemImage: "safari") }
                .fixedSize()
        }
    }
}

/// The Video tab: the video stream, then the audio stream as its own group.
private struct StreamDetails: View {
    let media: IngestedMedia

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let video = media.info.video {
                DetailGroup("Video") {
                    LabeledContent("Codec", value: [video.codec.uppercased(), video.profile].compactMap { $0 }.joined(separator: " · "))
                    if let width = video.width, let height = video.height {
                        LabeledContent("Size", value: "\(width) × \(height)")
                    }
                    if let rate = video.frameRate {
                        LabeledContent("Frame rate") {
                            Text(rate.displayString).help("\(rate.numerator)/\(rate.denominator)")
                        }
                    }
                    LabeledContent("Frames", value: media.keyframes.packetCount.formatted())
                    LabeledContent("Keyframes", value: keyframeSummary)
                    if let pixelFormat = video.pixelFormat { LabeledContent("Pixel format", value: pixelFormat) }
                }
            }
            if let audio = media.info.audio {
                DetailGroup("Audio") {
                    LabeledContent("Codec", value: audio.codec.uppercased())
                    if let rate = audio.sampleRate { LabeledContent("Sample rate", value: "\(rate.formatted()) Hz") }
                    if let channels = audio.channels {
                        LabeledContent("Channels", value: audio.channelLayout.map { "\(channels) (\($0))" } ?? "\(channels)")
                    }
                }
            }
        }
    }

    private var keyframeSummary: String {
        let times = media.keyframes.times
        guard times.count > 1, let first = times.first, let last = times.last else { return "\(times.count)" }
        let average = (last.seconds - first.seconds) / Double(times.count - 1)
        return "\(times.count) · every \(average.formatted(.number.precision(.fractionLength(0...2)))) s"
    }
}

/// A titled group of label–value rows, like a grouped form section.
private struct DetailGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
        }
        .labeledContentStyle(DetailRowStyle())
    }
}

/// The label on the left and the value on the right, wrapping long values.
private struct DetailRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.label
                .fixedSize()
            Spacer(minLength: 8)
            configuration.content
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .layoutPriority(1)
        }
    }
}
