import SwiftUI
import VidClipXCore

/// Metadata and quality picker for a pasted or dropped URL.
struct DownloadSheet: View {
    @Environment(DownloadModel.self) private var downloads
    @Environment(DownloadSettingsModel.self) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch downloads.phase {
            case let .fetchingMetadata(url):
                fetching(url)
            case let .choosing(choice):
                choosing(choice)
            default:
                EmptyView()
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    private func fetching(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Getting video info…").font(.headline)
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { downloads.cancelChoice() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func choosing(_ choice: DownloadModel.Choice) -> some View {
        let metadata = choice.metadata
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                RemoteThumbnail(url: metadata.thumbnail)
                    .frame(width: 192, height: 108)
                    .clipShape(.rect(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(metadata.title)
                        .font(.headline)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    if let uploader = metadata.uploader {
                        Text(uploader).foregroundStyle(.secondary)
                    }
                    if let duration = MediaFormatting.clock(metadata.duration) {
                        Label(duration, systemImage: "clock")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            Form {
                Picker("Quality", selection: Binding(get: { choice.selectedID }, set: { downloads.select($0) })) {
                    ForEach(choice.options) { option in
                        Text(option.label).tag(Optional(option.id))
                    }
                }
                LabeledContent("Save to") {
                    Text(settings.libraryFolder.path(percentEncoded: false))
                        .lineLimit(1)
                        .truncationMode(.head)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.columns)

            if let option = choice.selectedOption {
                selectionNote(option)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { downloads.cancelChoice() }
                    .keyboardShortcut(.cancelAction)
                Button("Download") { downloads.startDownload() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice.selectedOption == nil)
            }
        }
    }

    @ViewBuilder
    private func selectionNote(_ option: QualityOption) -> some View {
        let size = option.estimatedSize.map { "About \($0.formatted(.byteCount(style: .file)))." }
        let proxy = option.needsPreviewProxy
            ? "\(option.videoCodec?.displayName ?? "This codec") can’t be previewed directly; VidClipX will make an H.264 preview proxy when you open it."
            : nil
        let text = [size, proxy].compactMap(\.self).joined(separator: " ")
        if !text.isEmpty {
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A failed metadata fetch or download, with yt-dlp's stderr verbatim.
struct DownloadErrorView: View {
    let error: DownloadModel.PresentedError
    let onDismiss: () -> Void
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsView.tabKey) private var settingsTab = SettingsView.Tab.downloads

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(error.title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            Text(error.message)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let details = error.details {
                ScrollView([.vertical, .horizontal]) {
                    Text(details)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 90, maxHeight: 220)
                .background(.background.secondary, in: .rect(cornerRadius: 8))
            }

            if error.suggestsUpdatingYtDlp {
                Label {
                    Text("This looks like the site changed in a way the installed yt-dlp can’t handle. Updating yt-dlp in Settings → Tools usually fixes it.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .foregroundStyle(.secondary)
            }

            HStack {
                if let details = error.details {
                    Button("Copy Details") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(details, forType: .string)
                    }
                }
                Spacer()
                if error.suggestsUpdatingYtDlp {
                    Button("Open Tools Settings…") {
                        settingsTab = .tools
                        openSettings()
                    }
                }
                Button("OK", action: onDismiss)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}
