import AppKit
import SwiftUI
import VidClipXCore

/// The main window once tools are ready: Library sidebar, detail, URL field in the toolbar.
struct MainWindowView: View {
    @Environment(DownloadModel.self) private var downloads
    @Environment(LibraryModel.self) private var library
    @State private var urlText = ""
    @State private var isDropTargeted = false

    var body: some View {
        @Bindable var library = library
        @Bindable var downloads = downloads

        NavigationSplitView {
            LibrarySidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
        } detail: {
            if let item = library.selectedItem {
                LibraryVideoDetailView(item: item)
            } else {
                EditorPlaceholderView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                URLField(text: $urlText) { submit() }
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.lazy.compactMap({ DownloadURL.parse($0.absoluteString) }).first else { return false }
            downloads.request(url)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .sheet(item: Binding(get: { downloads.sheet }, set: { if $0 == nil { downloads.dismissSheet() } })) { sheet in
            switch sheet {
            case .download:
                DownloadSheet()
            case let .error(error):
                DownloadErrorView(error: error) { downloads.dismissSheet() }
            }
        }
        .alert(
            "A download is already running",
            isPresented: Binding(get: { downloads.conflict != nil }, set: { if !$0 { downloads.conflict = nil } }),
            presenting: downloads.conflict
        ) { _ in
            Button("Cancel Current Download", role: .destructive) { downloads.resolveConflict(cancelCurrent: true) }
            Button("Wait") { downloads.resolveConflict(cancelCurrent: false) }
                .keyboardShortcut(.defaultAction)
        } message: { conflict in
            Text("“\(conflict.currentTitle)” is still downloading. VidClipX downloads one video at a time. Cancel it and start the new one, or wait and start the new one when it finishes?")
        }
        .task(id: library.folder) { await library.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refresh() }
        }
    }

    private func submit() {
        guard !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if downloads.submit(urlText) { urlText = "" }
    }
}

private struct URLField: View {
    @Binding var text: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextField("Paste a video URL", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 260, idealWidth: 420, maxWidth: 520)
                .onSubmit(onSubmit)
            Button("Download", systemImage: "arrow.down.circle", action: onSubmit)
                .labelStyle(.titleAndIcon)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Fetch the video’s details and choose a quality")
        }
    }
}

/// Shown when nothing is selected, until the editor arrives in M2.
struct EditorPlaceholderView: View {
    var body: some View {
        ContentUnavailableView {
            Label("No Video Open", systemImage: "film")
        } description: {
            Text("Paste a video URL above, or drop a link on the window, to download it into your library.")
        }
    }
}

/// Loads a local image file off the main thread.
struct LocalThumbnail: View {
    let url: URL?
    var placeholderSymbol = "film"
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: placeholderSymbol).foregroundStyle(.secondary)
            }
        }
        .clipped()
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            let data = await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
            image = data.flatMap(NSImage.init(data:))
        }
    }
}

/// A thumbnail from the web (the Download sheet, before the file exists).
struct RemoteThumbnail: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Rectangle().fill(.quaternary)
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .clipped()
    }
}
