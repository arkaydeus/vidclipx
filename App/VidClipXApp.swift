import AppKit
import SwiftUI
import VidClipXCore

@main
struct VidClipXApp: App {
    @NSApplicationDelegateAdaptor private var delegate: DownloadTerminationDelegate
    @State private var tools: ToolsModel
    @State private var settings: DownloadSettingsModel
    @State private var library: LibraryModel
    @State private var downloads: DownloadModel
    @State private var editor: EditorModel
    @State private var editingSettings: EditingSettingsModel
    @State private var export: ExportModel
    @State private var exportSettings: ExportSettingsModel
    @State private var projects: ProjectModel
    @State private var updater = AppUpdater()

    init() {
        let tools = ToolsModel()
        let settings = DownloadSettingsModel()
        let library = LibraryModel(settings: settings)
        _tools = State(initialValue: tools)
        _settings = State(initialValue: settings)
        _library = State(initialValue: library)
        let downloads = DownloadModel(settings: settings, library: library) {
            guard let paths = tools.paths,
                  [paths.ytDlp, paths.ffmpeg, paths.ffprobe, paths.deno].allSatisfy({
                      FileManager.default.isExecutableFile(atPath: $0.path)
                  })
            else { return nil }
            return Downloader(tools: try YtDlpTools.managed(paths))
        }
        let editingSettings = EditingSettingsModel()
        let editor = EditorModel(editingSettings: editingSettings, makeIngest: EditorModel.managedIngest(tools))
        downloads.openFinishedDownloads(in: editor)
        let exportSettings = ExportSettingsModel()
        let export = ExportModel(
            editor: editor, library: library, makeRun: ExportModel.managedRun(tools),
            defaultOptions: { exportSettings.defaultOptions }
        )
        let projects = ProjectModel(editor: editor, export: export, library: library)
        _export = State(initialValue: export)
        _exportSettings = State(initialValue: exportSettings)
        _projects = State(initialValue: projects)
        _downloads = State(initialValue: downloads)
        _editor = State(initialValue: editor)
        _editingSettings = State(initialValue: editingSettings)
    }

    var body: some Scene {
        Window("VidClipX", id: "main") {
            RootView()
                .environment(tools)
                .environment(settings)
                .environment(library)
                .environment(downloads)
                .environment(editor)
                .environment(editingSettings)
                .environment(export)
                .environment(projects)
                .onAppear {
                    delegate.downloads = downloads
                    delegate.editor = editor
                    delegate.export = export
                    delegate.projects = projects
                }
                .onOpenURL { url in delegate.openURL(url) }
                .onChange(of: tools.mediaPaths != nil, initial: true) { _, ready in
                    delegate.mediaToolsReady = ready
                }
                .task {
                    let folder = settings.libraryFolder
                    await Task.detached(priority: .utility) { Downloader.removeStaleDownloads(in: folder) }.value
                }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton(updater: updater) }
            VidClipXCommands(editor: editor, export: export, projects: projects)
        }

        Settings {
            SettingsView()
                .environment(tools)
                .environment(settings)
                .environment(editingSettings)
                .environment(exportSettings)
                .environment(updater)
        }
    }
}


/// Opens files handed over by Finder (`.vidclipx` projects and media). Quitting writes any
/// pending autosave, then waits for a running download, ingest or export to stop its tools and
/// remove partial files.
@MainActor
final class DownloadTerminationDelegate: NSObject, NSApplicationDelegate {
    weak var downloads: DownloadModel?
    weak var editor: EditorModel?
    weak var export: ExportModel?
    weak var projects: ProjectModel? {
        didSet { openPendingFiles() }
    }
    var mediaToolsReady = false {
        didSet { openPendingFiles() }
    }
    private var isWaiting = false
    /// The latest file Finder asked to open before the window and media tools were ready.
    private var pendingFile: URL?

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: \.isFileURL) { openURL(url) }
    }

    func openURL(_ url: URL) {
        guard url.isFileURL else { return }
        pendingFile = url
        openPendingFiles()
    }

    private func openPendingFiles() {
        guard let projects, mediaToolsReady, let pendingFile else { return }
        self.pendingFile = nil
        projects.open(pendingFile)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isWaiting { return .terminateLater }
        guard projects?.canLeaveEditor() != false else { return .terminateCancel }
        let downloads = downloads
        let editor = editor
        let export = export
        downloads?.beginTermination()
        editor?.beginTermination()
        export?.beginTermination()
        guard downloads?.hasPendingTask == true || editor?.hasPendingTask == true || export?.hasPendingTask == true
        else { return .terminateNow }
        isWaiting = true
        Task {
            async let download: Void? = downloads?.finishForTermination()
            async let ingest: Void? = editor?.finishForTermination()
            async let exporting: Void? = export?.finishForTermination()
            _ = await (download, ingest, exporting)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
