import AppKit
import SwiftUI
import VidClipXCore

/// The inspector: the keep-ranges with their gain and fades, the master gain and meter, then
/// details of the open source and, for downloads, its library metadata.
struct InspectorView: View {
    @Environment(EditorModel.self) private var editor
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let media = editor.media {
            Form {
                EditInspectorSections(media: media)
                SourceSection(media: media, item: library.item(for: media.source))
                StreamsSection(media: media)
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView("No Source", systemImage: "info.circle", description: Text("Details of the open video appear here."))
        }
    }
}

private struct SourceSection: View {
    let media: IngestedMedia
    let item: LibraryVideo?

    var body: some View {
        Section("Source") {
            if let item {
                LabeledContent("Title") { Text(item.title).textSelection(.enabled) }
                if let uploader = item.uploader { LabeledContent("Uploader", value: uploader) }
            }
            LabeledContent("File") { Text(media.source.lastPathComponent).textSelection(.enabled) }
            LabeledContent("Size", value: media.record.fingerprint.size.formatted(.byteCount(style: .file)))
            if let duration = media.duration {
                LabeledContent("Duration", value: MediaFormatting.timecode(frame: media.frameGrid.frame(at: duration), rate: media.frameGrid.rate))
            }
            LabeledContent("Preview", value: media.plan.displayName)
            HStack {
                Button("Show in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([media.source])
                }
                if let page = item?.webpageURL {
                    Link(destination: page) { Label("Original Page", systemImage: "safari") }
                }
            }
        }
    }
}

private struct StreamsSection: View {
    let media: IngestedMedia

    var body: some View {
        if let video = media.info.video {
            Section("Video") {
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
            Section("Audio") {
                LabeledContent("Codec", value: audio.codec.uppercased())
                if let rate = audio.sampleRate { LabeledContent("Sample rate", value: "\(rate.formatted()) Hz") }
                if let channels = audio.channels {
                    LabeledContent("Channels", value: audio.channelLayout.map { "\(channels) (\($0))" } ?? "\(channels)")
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
