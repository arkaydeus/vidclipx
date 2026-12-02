import AppKit
import SwiftUI
import VidClipXCore

/// The main window once tools are ready: Library sidebar, the editor (player, transport and
/// timeline), the inspector, and the URL field in the toolbar.
struct MainWindowView: View {
    @Environment(DownloadModel.self) private var downloads
    @Environment(LibraryModel.self) private var library
    @Environment(EditorModel.self) private var editor
    @State private var urlText = ""
    @State private var isDropTargeted = false
    @AppStorage("ShowsInspector") private var showsInspector = true

    var body: some View {
        @Bindable var library = library
        @Bindable var downloads = downloads

        NavigationSplitView {
            LibrarySidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
        } detail: {
            EditorView()
                .navigationTitle(editor.sourceURL?.lastPathComponent ?? "VidClipX")
                .inspector(isPresented: $showsInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 220, ideal: 260, max: 360)
                }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                URLField(text: $urlText) { submit() }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Inspector", systemImage: "sidebar.trailing") { showsInspector.toggle() }
                    .help(showsInspector ? "Hide the inspector" : "Show the inspector")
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
            // A file opens in the editor; a web link starts a download.
            if let file = urls.first(where: \.isFileURL) {
                editor.open(file)
                return true
            }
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
        .onChange(of: library.selection) { _, selection in
            // Selecting a download opens it. Re-selecting the open file does nothing.
            if let item = library.items.first(where: { $0.id == selection }) { editor.open(item.mediaURL) }
        }
        .onChange(of: editor.sourceURL) { _, source in syncLibrarySelection(to: source) }
        .onChange(of: library.items) { _, _ in syncLibrarySelection(to: editor.sourceURL) }
        .task(id: library.folder) { await library.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refresh() }
        }
    }

    /// Highlights the open file in the Library, or nothing when it isn't a download.
    private func syncLibrarySelection(to source: URL?) {
        let id = source.flatMap { library.item(for: $0)?.id }
        if library.selection != id { library.selection = id }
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
