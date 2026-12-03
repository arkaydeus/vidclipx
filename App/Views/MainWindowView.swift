import AppKit
import SwiftUI
import VidClipXCore

/// The main window once tools are ready: Library sidebar, the editor (player, transport and
/// timeline), the inspector, and the URL field, Source/Edited toggle and Export in the toolbar.
struct MainWindowView: View {
    @Environment(DownloadModel.self) private var downloads
    @Environment(LibraryModel.self) private var library
    @Environment(EditorModel.self) private var editor
    @Environment(ExportModel.self) private var export
    @Environment(ProjectModel.self) private var projects
    @State private var urlText = ""
    @State private var isDropTargeted = false
    @AppStorage("ShowsInspector") private var showsInspector = true
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        NavigationSplitView {
            LibrarySidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
        } detail: {
            EditorView()
                .alert(
                    "Passthrough can’t export this clip accurately",
                    isPresented: Binding(get: { export.fallback != nil }, set: { if !$0 { export.dismissFallback() } }),
                    presenting: export.fallback
                ) { fallback in
                    if fallback.canSnap {
                        Button("Snap to Keyframes") { export.snapToKeyframes(fallback) }
                    }
                    Button("Full Re-encode (\(fallback.reencodeMode.title))") { export.fullReencode(fallback) }
                    Button("Cancel", role: .cancel) { export.dismissFallback() }
                } message: { fallback in
                    Text(fallbackMessage(fallback))
                }
                .navigationTitle(projects.windowTitle)
                .inspector(isPresented: $showsInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 220, ideal: 260, max: 360)
                }
                // A separate view from the Download sheet's, so both can be declared.
                .sheet(isPresented: Binding(get: { export.isSheetPresented }, set: { if !$0 { export.dismissSheet() } })) {
                    ExportSheet()
                }
                .alert(
                    "Export failed",
                    isPresented: Binding(get: { export.failure != nil }, set: { if !$0 { export.failure = nil } }),
                    presenting: export.failure
                ) { _ in
                    Button("OK") { export.failure = nil }
                } message: { failure in
                    Text([failure.message, failure.details].compactMap { $0 }.joined(separator: "\n\n"))
                }
                .alert(
                    "Locate the source file?",
                    isPresented: Binding(get: { projects.relinkRequest != nil }, set: { if !$0 { projects.cancelRelink() } }),
                    presenting: projects.relinkRequest
                ) { _ in
                    Button("Locate…") { projects.locateSource() }
                        .keyboardShortcut(.defaultAction)
                    Button("Cancel", role: .cancel) { projects.cancelRelink() }
                } message: { request in
                    Text(request.message)
                }
                .alert(
                    projects.failure?.title ?? "",
                    isPresented: Binding(get: { projects.failure != nil }, set: { if !$0 { projects.failure = nil } }),
                    presenting: projects.failure
                ) { _ in
                    Button("OK") { projects.failure = nil }
                } message: { failure in
                    Text(failure.message)
                }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                URLField(text: $urlText) { submit() }
            }
            ToolbarItem(placement: .primaryAction) {
                PreviewModePicker()
            }
            ToolbarItem(placement: .primaryAction) {
                ExportToolbarView()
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
            // A project or media file opens; a web link starts a download.
            if projects.open(urls) { return true }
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
        .onAppear { editor.attach(undoManager: undoManager) }
        .onChange(of: undoManager.map(ObjectIdentifier.init)) { editor.attach(undoManager: undoManager) }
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

    private func fallbackMessage(_ fallback: ExportModel.Fallback) -> String {
        var options: [String] = []
        if fallback.canSnap {
            options.append("Snap to Keyframes moves each cut to the nearest keyframe outside it and copies the video losslessly.")
        } else if !fallback.triedSnap {
            options.append("Snapping to keyframes can’t copy all kept video losslessly.")
        }
        options.append("Full Re-encode uses your original cut points and the Mac’s hardware encoder.")
        return ([fallback.reason] + options).joined(separator: "\n\n")
    }

    private func submit() {
        guard !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if downloads.submit(urlText) { urlText = "" }
    }
}

/// Source plays the whole file; Edited plays only the kept ranges with gain and fades.
private struct PreviewModePicker: View {
    @Environment(EditorModel.self) private var editor

    var body: some View {
        Picker("Preview", selection: Binding(get: { editor.previewMode }, set: { editor.setPreviewMode($0) })) {
            ForEach(EditorModel.PreviewMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .disabled(!editor.isReady || (editor.previewMode == .source && !editor.canPreviewEdited))
        .help(editor.canPreviewEdited || editor.previewMode == .edited
            ? "Source plays the whole file. Edited plays only the kept ranges, joined, with gain and fades."
            : "Add a keep-range (I, then O) to preview the edit.")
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
