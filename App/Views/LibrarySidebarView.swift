import SwiftUI
import VidClipXCore

/// Library sidebar: the running download (if any), then every download in the library folder.
struct LibrarySidebarView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(DownloadModel.self) private var downloads

    var body: some View {
        @Bindable var library = library

        List(selection: $library.selection) {
            if let active = downloads.activeDownload {
                Section("Downloading") {
                    ActiveDownloadRow(
                        download: active, isCancelling: downloads.isCancelling,
                        canCancel: downloads.canCancelDownload, queuedURL: downloads.queuedURL
                    ) { downloads.cancelDownload() }
                    .selectionDisabled()
                }
            }
            Section("Library") {
                ForEach(library.items) { item in
                    LibraryRow(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button("Show in Finder") { library.reveal(item) }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if library.items.isEmpty && downloads.activeDownload == nil {
                ContentUnavailableView(
                    "No Downloads Yet", systemImage: "square.and.arrow.down",
                    description: Text("Videos you download appear here.")
                )
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Show Library Folder", systemImage: "folder") { library.revealFolder() }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderless)
                    .help(library.folder.path(percentEncoded: false))
                Spacer()
            }
            .padding(10)
        }
    }
}

private struct LibraryRow: View {
    let item: LibraryVideo

    var body: some View {
        HStack(spacing: 10) {
            LocalThumbnail(url: item.thumbnailURL)
                .frame(width: 64, height: 36)
                .clipShape(.rect(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(2)
                if let duration = MediaFormatting.clock(item.duration) {
                    Text(duration)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ActiveDownloadRow: View {
    let download: DownloadModel.ActiveDownload
    let isCancelling: Bool
    let canCancel: Bool
    let queuedURL: URL?
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                RemoteThumbnail(url: download.thumbnail)
                    .frame(width: 64, height: 36)
                    .clipShape(.rect(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 2) {
                    Text(download.title).lineLimit(2)
                    Text(download.qualityLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Cancel Download", systemImage: "xmark.circle.fill", action: onCancel)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(!canCancel)
                    .help("Cancel Download")
            }
            if isCancelling {
                ProgressView().progressViewStyle(.linear)
                Text("Cancelling…").font(.caption).foregroundStyle(.secondary)
            } else if !canCancel {
                ProgressView().progressViewStyle(.linear)
                Text("Refreshing library…").font(.caption).foregroundStyle(.secondary)
            } else {
                if let fraction = download.progress.fraction {
                    ProgressView(value: fraction).progressViewStyle(.linear)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                let detail = MediaFormatting.progressLine(download.progress)
                Text(detail.isEmpty ? download.progress.stageDescription : "\(download.progress.stageDescription) · \(detail)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            if let queuedURL {
                Text("Next: \(queuedURL.host() ?? queuedURL.absoluteString)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Details for a library item. Opening it in the editor arrives in M2.
struct LibraryVideoDetailView: View {
    let item: LibraryVideo
    @Environment(LibraryModel.self) private var library

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                LocalThumbnail(url: item.thumbnailURL)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: 640)
                    .clipShape(.rect(cornerRadius: 10))
                Text(item.title)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    if let duration = MediaFormatting.clock(item.duration) {
                        row("Duration", duration)
                    }
                    if let uploader = item.uploader { row("Uploader", uploader) }
                    row("File", item.mediaURL.lastPathComponent)
                    if let size = item.fileSize { row("Size", size.formatted(.byteCount(style: .file))) }
                }
                HStack {
                    Button("Show in Finder", systemImage: "folder") { library.reveal(item) }
                    if let page = item.webpageURL {
                        Link(destination: page) { Label("Open Original Page", systemImage: "safari") }
                    }
                }
                Text("Preview and editing arrive in a later version.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}
