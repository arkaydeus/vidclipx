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

    struct OpenRequest: Equatable {
        let url: URL
        let project: Project
        let updatesSource: Bool
    }

    enum AutosaveRecovery {
        case retry, saveAs, discard, cancel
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
    private let recoverAutosave: @MainActor (String) -> AutosaveRecovery

    /// The project file the open source came from or was last saved to, and that source's path.
    private var document: (url: URL, sourcePath: String)?
    /// What the autosave file holds for the open source (or what it was restored from).
    private var savedState: SavedState?
    private var pendingAutosave: SavedState?
    private var autosaveTask: Task<Void, Never>?
    private var editorSessionID = UUID()
    private var isRecoveringAutosave = false
    private(set) var autosaveError: String?

    init(
        editor: EditorModel, export: ExportModel, library: LibraryModel,
        recents: RecentFilesModel = RecentFilesModel(key: RecentFilesModel.projectsKey),
        autosave: AutosaveStore = AutosaveStore(), autosaveDelay: Duration = .seconds(1),
        chooseFile: @escaping ChooseFile = ProjectModel.runOpenPanel,
        chooseSaveLocation: @escaping ChooseSaveLocation = ProjectModel.runSavePanel,
        chooseSource: @escaping ChooseSource = ProjectModel.runLocatePanel,
        recoverAutosave: @escaping @MainActor (String) -> AutosaveRecovery = ProjectModel.runAutosaveAlert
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
        self.recoverAutosave = recoverAutosave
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
        guard !isRecoveringAutosave else { return }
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
            open(OpenRequest(url: url, project: project, updatesSource: needsUpdate), source: source)
        case let .needsRelink(reason):
            relinkRequest = RelinkRequest(projectURL: url, project: project, reason: reason)
        }
    }

    /// The relink prompt's Locate… button stages a replacement source for ingest.
    func locateSource() {
        guard let request = relinkRequest else { return }
        relinkRequest = nil
        let sessionID = editorSessionID
        guard let chosen = chooseSource(request.project.source),
              editorSessionID == sessionID, relinkRequest == nil else { return }
        var project = request.project
        do {
            project.source = try ProjectSource(file: chosen)
        } catch {
            failure = Failure(title: "Couldn’t use “\(chosen.lastPathComponent)”", message: error.localizedDescription)
            return
        }
        open(
            OpenRequest(url: request.projectURL, project: project, updatesSource: true),
            source: URL(filePath: project.source.path)
        )
    }

    func cancelRelink() { relinkRequest = nil }

    private func open(_ request: OpenRequest, source: URL) {
        let path = EditorModel.canonicalPath(source)
        if let media = editor.media, media.source.path == path,
           (try? SourceFingerprint.of(source)) == media.record.fingerprint,
           request.project.source.matches(media.record.fingerprint),
           !request.updatesSource || editor.player.player.currentItem?.status == .readyToPlay {
            // The source is already open: the project's edit replaces the current one (undoable).
            guard editorCanReplaceSource(editor) else { return }
            editor.dismissReplacementFailure()
            let project = commit(request, for: media)
            editor.replaceEdit(with: project.edit, actionName: "Open Project")
            export.restoreOptions(project.export)
            document = (request.url, path)
            stateDidChange()
            editor.requestFocus()
            return
        }
        editor.openProjectSource(source, project: request)
    }

    /// Called only after a candidate can play, or when its source is already open.
    private func commit(_ request: OpenRequest, for media: IngestedMedia) -> Project {
        var project = request.project
        if request.updatesSource {
            project.source = ProjectSource(fingerprint: media.record.fingerprint, includingBookmark: true)
            do {
                try project.write(to: request.url)
            } catch {
                failure = Failure(
                    title: "Couldn’t update the project",
                    message: "\(error.localizedDescription) The edit opens with the new source; choose File → Save As… to keep the change."
                )
            }
        }
        return project
    }

    // MARK: Saving

    /// File → Save: to the open project, or Save As… when there isn't one.
    func save() {
        if let documentURL { write(to: documentURL) } else { saveAs() }
    }

    /// File → Save As…: `<title>.vidclipx`, in `<library>/Projects` or beside the open project.
    func saveAs() {
        let sessionID = editorSessionID
        guard let state = currentState, let url = chooseLocation(for: state) else { return }
        guard editorSessionID == sessionID else { return }
        write(to: url)
    }

    private func chooseLocation(for state: SavedState) -> URL? {
        let source = URL(filePath: state.fingerprint.path)
        let folder: URL
        let name: String
        if let documentURL {
            folder = documentURL.deletingLastPathComponent()
            name = documentURL.lastPathComponent
        } else {
            folder = ProjectNaming.projectsFolder(in: library.folder)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let title = library.item(for: source)?.title ?? source.deletingPathExtension().lastPathComponent
            name = ProjectNaming.suggestedFileName(title: title)
        }
        return chooseSaveLocation(folder, name)
    }

    private func write(to url: URL) {
        guard let state = currentState else { return }
        if write(state, to: url) { document = (url, state.fingerprint.path) }
    }

    private func write(_ state: SavedState, to url: URL, recoveringAutosave: Bool = false) -> Bool {
        do {
            let sameSource = (try? SourceFingerprint.of(URL(filePath: state.fingerprint.path))) == state.fingerprint
            guard sameSource || recoveringAutosave else {
                failure = Failure(
                    title: "Couldn’t save the project",
                    message: "The source changed on disk after it was opened. Restore the original file before saving these edits."
                )
                return false
            }
            let source = ProjectSource(fingerprint: state.fingerprint, includingBookmark: sameSource)
            let project = Project(source: source, edit: state.edit, export: state.export)
            try project.write(to: url)
            recents.note(url)
            return true
        } catch {
            failure = Failure(title: "Couldn’t save the project", message: error.localizedDescription)
            return false
        }
    }

    // MARK: EditorSessionDelegate

    func editorCanReplaceSource(_ editor: EditorModel) -> Bool {
        guard canLeaveEditor() else { return false }
        editorSessionID = UUID()
        export.dismissSheet()
        return true
    }

    func editor(_ editor: EditorModel, validate request: OpenRequest, for media: IngestedMedia) throws {
        let fingerprint = media.record.fingerprint
        guard request.project.source.matches(fingerprint),
              (try? SourceFingerprint.of(media.source)) == fingerprint else { throw IngestError.sourceChanged }
    }

    func editor(_ editor: EditorModel, restoredEditFor media: IngestedMedia, project request: OpenRequest?) -> EditModel? {
        let project: Project?
        if let request {
            project = commit(request, for: media)
            document = (request.url, media.source.path)
            savedState = nil
        } else {
            project = autosave.load(for: media.record.fingerprint)
            document = nil
            savedState = project.map { SavedState(fingerprint: media.record.fingerprint, edit: $0.edit, export: $0.export) }
        }
        export.restoreOptions(project?.export)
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

    /// Schedules an autosave of the open source, after a short pause so drags and typing
    /// write once.
    private func stateDidChange() {
        guard let state = currentState else { return }
        autosaveTask?.cancel()
        autosaveTask = nil
        guard state != savedState else {
            pendingAutosave = nil
            autosaveError = nil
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

    /// Writes a pending autosave now. A failed write leaves the snapshot available for retry.
    @discardableResult
    func flushAutosave() -> Bool {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard let state = pendingAutosave else { return true }
        do {
            try autosave.save(edit: state.edit, export: state.export, for: state.fingerprint)
            pendingAutosave = nil
            savedState = state
            autosaveError = nil
            return true
        } catch {
            autosaveError = error.localizedDescription
            return false
        }
    }

    /// Before a switch, close or quit, let the user decide how to recover a failed write.
    func canLeaveEditor() -> Bool {
        guard !isRecoveringAutosave else { return false }
        if flushAutosave() { return true }
        guard let error = autosaveError, let state = pendingAutosave else { return false }
        isRecoveringAutosave = true
        defer { isRecoveringAutosave = false }
        switch recoverAutosave(error) {
        case .retry:
            guard !flushAutosave() else { return true }
            failure = Failure(title: "Couldn’t autosave the edit", message: autosaveError ?? error)
            return false
        case .saveAs:
            guard let url = chooseLocation(for: state), write(state, to: url, recoveringAutosave: true) else { return false }
        case .discard:
            break
        case .cancel:
            return false
        }
        pendingAutosave = nil
        autosaveError = nil
        return true
    }

    var hasPendingAutosave: Bool { pendingAutosave != nil }

    // MARK: Panels

    static func runAutosaveAlert(error: String) -> AutosaveRecovery {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn’t autosave the edit"
        alert.informativeText = "\(error) Retry the autosave, save a project elsewhere, or discard the unsaved changes."
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Save As…")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .retry
        case .alertThirdButtonReturn: return .saveAs
        case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1):
            return .discard
        default: return .cancel
        }
    }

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
