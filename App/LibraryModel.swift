import AppKit
import Observation
import VidClipXCore

/// Download preferences from Settings. Changes persist immediately.
@MainActor
@Observable
final class DownloadSettingsModel {
    var libraryFolder: URL {
        didSet { save() }
    }

    var defaultQuality: DownloadQuality {
        didSet { save() }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let settings = DownloadSettings.load(from: defaults)
        libraryFolder = settings.libraryFolder
        defaultQuality = settings.defaultQuality
    }

    var isDefaultLibraryFolder: Bool {
        libraryFolder.standardizedFileURL.path == DownloadSettings.defaultLibraryFolder.standardizedFileURL.path
    }

    func useDefaultLibraryFolder() { libraryFolder = DownloadSettings.defaultLibraryFolder }

    /// Asks for a new library folder with an open panel.
    func chooseLibraryFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where VidClipX saves downloads."
        panel.directoryURL = libraryFolder
        if panel.runModal() == .OK, let url = panel.url { libraryFolder = url }
    }

    private func save() {
        DownloadSettings(libraryFolder: libraryFolder, defaultQuality: defaultQuality).save(to: defaults)
    }
}

/// The Library sidebar: downloads found by scanning the library folder. Selecting one opens it
/// in the editor.
@MainActor
@Observable
final class LibraryModel {
    private(set) var items: [LibraryVideo] = []
    var selection: LibraryVideo.ID?

    private let settings: DownloadSettingsModel
    private var generation = 0
    private let scan: @Sendable (URL) async -> [LibraryVideo]

    init(
        settings: DownloadSettingsModel,
        scan: @escaping @Sendable (URL) async -> [LibraryVideo] = { folder in
            await Task.detached(priority: .userInitiated) { LibraryScanner.scan(folder) }.value
        }
    ) {
        self.settings = settings
        self.scan = scan
    }

    var folder: URL { settings.libraryFolder }
    var selectedItem: LibraryVideo? { items.first { $0.id == selection } }

    /// Rescans the library folder off the main thread. A newer refresh supersedes older ones.
    func refresh() async {
        generation += 1
        let current = generation
        let folder = folder
        let scanned = await scan(folder)
        guard current == generation, folder == self.folder else { return }
        items = scanned
        if let selection, !scanned.contains(where: { $0.id == selection }) { self.selection = nil }
    }

    func openSelection(_ id: LibraryVideo.ID?, in editor: EditorModel) {
        if let item = items.first(where: { $0.id == id }) { editor.open(item.mediaURL) }
    }

    /// The library item for a file, comparing resolved paths.
    func item(for file: URL) -> LibraryVideo? {
        let path = EditorModel.canonicalPath(file)
        return items.first { EditorModel.canonicalPath($0.mediaURL) == path }
    }

    /// Selects the item for a file in the library (paths may differ by symlinks, e.g. /private).
    func select(fileNamed name: String) {
        selection = items.first { $0.mediaURL.lastPathComponent == name }?.id
    }

    func reveal(_ item: LibraryVideo) {
        NSWorkspace.shared.activateFileViewerSelecting([item.mediaURL])
    }

    func revealFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}
