import AppKit
import OSLog
import SwiftUI
import VidClipXCore

/// The main window once tools are ready: Library sidebar, the editor (player, transport, edit
/// bar and timeline), the inspector, and the URL field and Export in the toolbar.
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
                .titlebarMatchesSidebars()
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
                    // Each button clears the failure itself: Reopen keeps it when the editor declines.
                    isPresented: Binding(get: { export.failure != nil }, set: { _ in }),
                    presenting: export.failure
                ) { failure in
                    if export.canReopen(failure) {
                        Button("Reopen") { export.reopen(failure) }
                        Button("Cancel", role: .cancel) { export.failure = nil }
                    } else {
                        Button("OK") { export.failure = nil }
                    }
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
        // The toolbar's own background (a scroll-edge strip over the window background) is a
        // different shade from the sidebars' glass; without it the inspector's glass reaches the
        // top, and the editor column draws the same glass under the toolbar.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                URLField(text: $urlText) { submit() }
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

private struct URLField: View {
    /// Allowance for the Download button's own trailing inset in the URL capsule.
    private static let downloadButtonInset: CGFloat = 5

    @Binding var text: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            styledTextField
                .frame(minWidth: 260, idealWidth: 420, maxWidth: 520)
                .onSubmit(onSubmit)
            Button("Download", systemImage: "arrow.down.circle", action: onSubmit)
                .labelStyle(.titleAndIcon)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Fetch the video’s details and choose a quality")
        }
        // Account for the Download button's inset when balancing the gaps at the capsule ends.
        .padding(.leading, ExportToolbarView.capsuleInset)
        .padding(.trailing, ExportToolbarView.capsuleInset - Self.downloadButtonInset)
    }

    @ViewBuilder private var styledTextField: some View {
        let field = TextField("Paste a video URL", text: $text)
        if #available(macOS 26, *) {
            // The Liquid Glass capsule supplies the field's visible boundary.
            field.textFieldStyle(.plain)
        } else {
            field.textFieldStyle(.roundedBorder)
        }
    }
}

extension View {
    /// Fills the title bar strip above this view with the glass the Library sidebar and the
    /// inspector are made of, so the toolbar and both sidebars read as one surface.
    func titlebarMatchesSidebars() -> some View {
        background(alignment: .top) {
            // A zero-height anchor at the top of the content; its background grows up through
            // the toolbar's safe area to the top of the window.
            Color.clear
                .frame(height: 0)
                .background { SidebarGlass().ignoresSafeArea(edges: .top) }
        }
    }
}

/// The sidebar's material. On macOS 26 and later AppKit draws split-view sidebars and
/// inspectors with a dedicated Liquid Glass variant that has no public API; plain glass is
/// lighter. `SidebarGlassVariant` sets that variant only when it is safe to and checks it took
/// effect; otherwise the strip is plain glass. Before macOS 26 sidebars use the behind-window
/// sidebar material.
private struct SidebarGlass: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            SidebarGlassVariant.apply(to: glass)
            return glass
        }
        let material = NSVisualEffectView()
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        return material
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// The private `NSGlassEffectView` variant AppKit gives a `NavigationSplitView` sidebar, which
/// no public API selects (see DECISIONS, "Toolbar colour"). Every use is guarded so a macOS
/// release that removes or renumbers it degrades to plain glass, never a crash, and logs it.
/// `LayoutTests` checks the variant still applies on the OS the tests run on.
enum SidebarGlassVariant {
    /// The sidebar's variant on macOS 26–27 (the inspector's is 19 and looks the same).
    static let sidebar = 18

    private static let key = "_variant"
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.arktech.vidclipx", category: "SidebarGlass")

    /// Sets the sidebar variant on `view` and reports whether it reads back. Key-value coding
    /// raises an Objective-C exception (which Swift can't catch) for a key with no accessor, so
    /// it is used only when both accessors exist: KVC then calls `set_variant:` and `_variant`
    /// directly and never reaches `setValue(_:forUndefinedKey:)`.
    @discardableResult
    static func apply(_ variant: Int = sidebar, to view: NSObject) -> Bool {
        guard view.responds(to: NSSelectorFromString("set\(key):")),
              view.responds(to: NSSelectorFromString(key))
        else {
            log.notice("The sidebar glass variant isn't available; the toolbar strip uses plain glass.")
            return false
        }
        view.setValue(variant, forKey: key)
        guard (view.value(forKey: key) as? Int) == variant else {
            log.notice("The sidebar glass variant didn't apply; the toolbar strip may not match the sidebars.")
            return false
        }
        return true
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
