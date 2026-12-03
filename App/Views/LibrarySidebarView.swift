import AppKit
import SwiftUI
import VidClipXCore

/// Library sidebar: the running download (if any), recent projects, then every download in the
/// library folder. Selecting a download or clicking a project opens it in the editor.
struct LibrarySidebarView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(DownloadModel.self) private var downloads
    @Environment(EditorModel.self) private var editor
    @Environment(ProjectModel.self) private var projects

    var body: some View {
        List(selection: Binding(get: { library.selection }, set: { selection in
            guard selection != library.selection else { return }
            library.selection = selection
            library.openSelection(selection, in: editor)
        })) {
            if let active = downloads.activeDownload {
                Section("Downloading") {
                    ActiveDownloadRow(
                        download: active, isCancelling: downloads.isCancelling,
                        canCancel: downloads.canCancelDownload, queuedURL: downloads.queuedURL
                    ) { downloads.cancelDownload() }
                    .selectionDisabled()
                }
            }
            if !projects.recents.urls.isEmpty {
                Section("Recent Projects") {
                    ForEach(projects.recents.urls, id: \.self) { url in
                        ProjectRow(url: url, isOpen: projects.documentURL.map(EditorModel.canonicalPath) == EditorModel.canonicalPath(url)) {
                            projects.openRecentProject(url)
                        }
                        .selectionDisabled()
                        .contextMenu {
                            Button("Open") { projects.openRecentProject(url) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            Divider()
                            Button("Remove from Recent Projects") { projects.recents.remove(url) }
                        }
                    }
                }
            }
            Section("Library") {
                ForEach(library.items) { item in
                    LibraryRow(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button("Show in Finder") { library.reveal(item) }
                            if let page = item.webpageURL {
                                Link("Open Original Page", destination: page)
                            }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if library.items.isEmpty && downloads.activeDownload == nil && projects.recents.urls.isEmpty {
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

/// A recent `.vidclipx` project: its name and folder. Clicking opens it.
private struct ProjectRow: View {
    let url: URL
    let isOpen: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text")
                    .font(.title3)
                    .foregroundStyle(isOpen ? Color.accentColor : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.deletingPathExtension().lastPathComponent)
                        .fontWeight(isOpen ? .semibold : .regular)
                        .lineLimit(1)
                    Text(url.deletingLastPathComponent().path(percentEncoded: false).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(url.path(percentEncoded: false))
        .accessibilityHint("Opens the project")
    }
}

private extension String {
    var abbreviatingWithTildeInPath: String { (self as NSString).abbreviatingWithTildeInPath }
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
