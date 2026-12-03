import AppKit
import Observation
import UniformTypeIdentifiers
import VidClipXCore

extension UTType {
    /// `.vidclipx`, declared as an exported type in Info.plist so Finder opens it in VidClipX.
    static let vidClipXProject = UTType(exportedAs: Project.typeIdentifier, conformingTo: .json)
}

/// Projects and autosave (spec §4.8, §12).
///
/// - **Autosave:** every change to the open source's edit or export choices is written, after a
///   short pause, to a hidden per-source project in Application Support. Reopening the source
///   (from the Library, File → Open or Open Recent) restores it. Replacing the source, closing it
///   and quitting write any pending change first.
/// - **Projects:** File → Save / Save As… write a `.vidclipx` file for sharing and archiving;
///   File → Open…, Open Recent, the Library's recent projects, a drop and Finder open one. Opening
///   a project replaces the open source (after its autosave). When the project's source can't be
///   found, the user is asked to locate it, and the project is updated to point at the new file.
@MainActor
@Observable
final class ProjectModel: EditorSessionDelegate {
    struct RelinkRequest: Identifiable, Equatable {
        let id = UUID()
        var projectURL: URL
        var project: Project
        var reason: RelinkReason

        var message: String {
            let what = switch reason {
            case .missing: "can’t be found. It may have been moved to another disk, renamed or deleted."
            case .changed: "has changed since the project was saved."
            }
            return """
                “\(projectURL.deletingPathExtension().lastPathComponent)” uses \(project.source.path), which \(what) \
                Locate the source file to open the project; the project will be updated to use it.
                """
        }
    }

    struct Failure: Identifiable, Equatable {
        let id = UUID()
        var title: String
        var message: String
    }

    /// The source's state as saved with it.
    struct SavedState: Equatable {
        var fingerprint: SourceFingerprint
        var edit: EditModel
        var export: ExportOptions
    }

    typealias ChooseFile = @MainActor () -> URL?
    typealias ChooseSaveLocation = @MainActor (_ folder: URL, _ name: String) -> URL?
    typealias ChooseSource = @MainActor (_ missing: ProjectSource) -> URL?

    /// Shown while the user decides whether to locate a project's missing source.
    private(set) var relinkRequest: RelinkRequest?
    var failure: Failure?
    /// Recent `.vidclipx` files, newest first: the Library sidebar and File → Open Recent.
    let recents: RecentFilesModel

    private let editor: EditorModel
    private let export: ExportModel
    private let library: LibraryModel
    private let autosave: AutosaveStore
    private let autosaveDelay: Duration
    private let chooseFile: ChooseFile
    private let chooseSaveLocation: ChooseSaveLocation
    private let chooseSource: ChooseSource

    /// The project file the open source came from or was last saved to, and that source's path.
    private var document: (url: URL, sourcePath: String)?
    /// A project whose source is being opened; its edit is restored when the source is ready.
    private var pendingProject: (url: URL, sourcePath: String, project: Project)?
    /// What the autosave file holds for the open source (or what it was restored from).
    private var savedState: SavedState?
    private var pendingAutosave: SavedState?
    private var autosaveTask: Task<Void, Never>?
    private var isRestoring = false
    private(set) var autosaveError: String?

    init(
        editor: EditorModel, export: ExportModel, library: LibraryModel,
        recents: RecentFilesModel = RecentFilesModel(key: RecentFilesModel.projectsKey),
        autosave: AutosaveStore = AutosaveStore(), autosaveDelay: Duration = .seconds(1),
        chooseFile: @escaping ChooseFile = ProjectModel.runOpenPanel,
        chooseSaveLocation: @escaping ChooseSaveLocation = ProjectModel.runSavePanel,
        chooseSource: @escaping ChooseSource = ProjectModel.runLocatePanel
    ) {
        self.editor = editor
        self.export = export
        self.library = library
        self.recents = recents
        self.autosave = autosave
        self.autosaveDelay = autosaveDelay
        self.chooseFile = chooseFile
        self.chooseSaveLocation = chooseSaveLocation
        self.chooseSource = chooseSource
        editor.session = self
        export.onOptionsChange = { [weak self] in self?.stateDidChange() }
    }

    // MARK: State

    /// The project file for the open source, if it was opened from or saved to one.
    var documentURL: URL? {
        guard let document, document.sourcePath == editor.media?.source.path else { return nil }
        return document.url
    }

    /// The window title: the project's name, else the source's file name.
    var windowTitle: String {
        documentURL?.deletingPathExtension().lastPathComponent ?? editor.sourceURL?.lastPathComponent ?? "VidClipX"
    }

    var canSave: Bool { editor.media != nil }

    static func isProject(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == Project.fileExtension
    }

    // MARK: Opening

    /// File → Open…: a video or audio file, or a project.
    func showOpenPanel() {
        if let url = chooseFile() { open(url) }
    }

    /// Opens a project, or a media file in the editor.
    func open(_ url: URL) {
        if Self.isProject(url) { openProject(at: url) } else { editor.open(url) }
    }

    /// Finder (or a drop) handed over files: the first one opens.
    @discardableResult
    func open(_ urls: [URL]) -> Bool {
        guard let file = urls.first(where: \.isFileURL) else { return false }
        open(file)
        return true
    }

    func openRecentProject(_ url: URL) {
        guard recents.urls.contains(url) else { return }
        openProject(at: url)
    }

    func openProject(at url: URL) {
        let project: Project
        do {
            project = try Project.read(from: url)
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) { recents.remove(url) }
            failure = Failure(title: "Couldn’t open “\(url.lastPathComponent)”", message: error.localizedDescription)
            return
        }
        relinkRequest = nil
        recents.note(url)
        switch project.source.resolve() {
        case let .found(source, needsUpdate):
            var project = project
            // The bookmark found the source somewhere new: keep the reference current.
            if needsUpdate, let current = try? ProjectSource(file: source) {
                project.source = current
                try? project.write(to: url)
            }
            open(project, from: url, source: source)
        case let .needsRelink(reason):
            relinkRequest = RelinkRequest(projectURL: url, project: project, reason: reason)
        }
    }

    /// The relink prompt's Locate… button: choose the source, update the project and open it.
    func locateSource() {
        guard let request = relinkRequest else { return }
        relinkRequest = nil
        guard let chosen = chooseSource(request.project.source) else { return }
        var project = request.project
        do {
            project.source = try ProjectSource(file: chosen)
        } catch {
            failure = Failure(title: "Couldn’t use “\(chosen.lastPathComponent)”", message: error.localizedDescription)
            return
        }
        do {
            try project.write(to: request.projectURL)
        } catch {
            failure = Failure(
                title: "Couldn’t update the project",
                message: "\(error.localizedDescription) The edit opens with the new source; choose File → Save As… to keep the change."
            )
        }
        open(project, from: request.projectURL, source: URL(filePath: project.source.path))
    }

    func cancelRelink() { relinkRequest = nil }

    private func open(_ project: Project, from url: URL, source: URL) {
        let path = EditorModel.canonicalPath(source)
        if let media = editor.media, media.source.path == path,
           (try? SourceFingerprint.of(source)) == media.record.fingerprint {
            // The source is already open: the project's edit replaces the current one (undoable).
            pendingProject = nil
            editor.replaceEdit(with: project.edit, actionName: "Open Project")
            restoreExportOptions(project.export)
            document = (url, path)
            stateDidChange()
            editor.requestFocus()
            return
        }
        pendingProject = (url, path, project)
        editor.open(source)
    }

    // MARK: Saving

    /// File → Save: to the open project, or Save As… when there isn't one.
    func save() {
        if let documentURL { write(to: documentURL) } else { saveAs() }
    }

    /// File → Save As…: `<title>.vidclipx`, in `<library>/Projects` or beside the open project.
    func saveAs() {
        guard let media = editor.media else { return }
        let folder: URL
        let name: String
        if let documentURL {
            folder = documentURL.deletingLastPathComponent()
            name = documentURL.lastPathComponent
        } else {
            folder = ProjectNaming.projectsFolder(in: library.folder)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let title = library.item(for: media.source)?.title ?? media.source.deletingPathExtension().lastPathComponent
            name = ProjectNaming.suggestedFileName(title: title)
        }
        guard let url = chooseSaveLocation(folder, name) else { return }
        write(to: url)
    }

    private func write(to url: URL) {
        guard let media = editor.media else { return }
        do {
            let project = Project(source: try ProjectSource(file: media.source), edit: editor.edit, export: export.optionsToSave)
            try project.write(to: url)
            document = (url, media.source.path)
            recents.note(url)
        } catch {
            failure = Failure(title: "Couldn’t save the project", message: error.localizedDescription)
        }
    }

    // MARK: EditorSessionDelegate

    func editorWillReplaceSource(_ editor: EditorModel) {
        flushAutosave()
    }

    func editor(_ editor: EditorModel, restoredEditFor media: IngestedMedia) -> EditModel? {
        let project: Project?
        if let pendingProject, pendingProject.sourcePath == media.source.path {
            project = pendingProject.project
            document = (pendingProject.url, media.source.path)
            savedState = nil
        } else {
            project = autosave.load(for: media.record.fingerprint)
            document = nil
            savedState = project.map { SavedState(fingerprint: media.record.fingerprint, edit: $0.edit, export: $0.export) }
        }
        pendingProject = nil
        restoreExportOptions(project?.export)
        return project?.edit
    }

    func editorDidOpenSource(_ editor: EditorModel) {
        guard let state = currentState else { return }
        if savedState == nil, document != nil {
            // Opened from a project: autosave it, so reopening the source shows the same edit.
            stateDidChange()
        } else if savedState == nil {
            // A new edit: nothing is written until it changes.
            savedState = state
        }
    }

    func editorEditDidChange(_ editor: EditorModel) {
        stateDidChange()
    }

    // MARK: Autosave

    private var currentState: SavedState? {
        guard let media = editor.media else { return nil }
        return SavedState(fingerprint: media.record.fingerprint, edit: editor.edit, export: export.optionsToSave)
    }

    private func restoreExportOptions(_ options: ExportOptions?) {
        isRestoring = true
        export.restoreOptions(options)
        isRestoring = false
    }

    /// Schedules an autosave of the open source, after a short pause so drags and typing
    /// write once.
    private func stateDidChange() {
        guard !isRestoring, let state = currentState else { return }
        autosaveTask?.cancel()
        autosaveTask = nil
        guard state != savedState else {
            pendingAutosave = nil
            return
        }
        pendingAutosave = state
        let delay = autosaveDelay
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flushAutosave()
        }
    }

    /// Writes a pending autosave now (before replacing the source, closing it, or quitting).
    func flushAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard let state = pendingAutosave else { return }
        pendingAutosave = nil
        do {
            try autosave.save(edit: state.edit, export: state.export, for: state.fingerprint)
            savedState = state
            autosaveError = nil
        } catch {
            // Autosave is best-effort; the edit stays in memory and the next change retries.
            autosaveError = error.localizedDescription
        }
    }

    var hasPendingAutosave: Bool { pendingAutosave != nil }

    // MARK: Panels

    static func runOpenPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audiovisualContent, .vidClipXProject]
        panel.allowsOtherFileTypes = true
        panel.prompt = "Open"
        panel.message = "Choose a video or audio file, or a VidClipX project."
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func runSavePanel(folder: URL, name: String) -> URL? {
        let panel = NSSavePanel()
        panel.directoryURL = folder
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.vidClipXProject]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.prompt = "Save"
        panel.message = "Save the edit as a VidClipX project. It refers to the source file; it doesn’t copy it."
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func runLocatePanel(missing: ProjectSource) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audiovisualContent]
        panel.allowsOtherFileTypes = true
        let folder = URL(filePath: missing.path).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: folder.path) { panel.directoryURL = folder }
        panel.prompt = "Use File"
        panel.message = "Locate “\(missing.fileName)”, the source of this project."
        return panel.runModal() == .OK ? panel.url : nil
    }
}
