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
        _export = State(initialValue: ExportModel(editor: editor, library: library, makeRun: ExportModel.managedRun(tools)))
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
                .onAppear {
                    delegate.downloads = downloads
                    delegate.editor = editor
                    delegate.export = export
                }
                .task {
                    let folder = settings.libraryFolder
                    await Task.detached(priority: .utility) { Downloader.removeStaleDownloads(in: folder) }.value
                }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton(updater: updater) }
            VidClipXCommands(editor: editor, export: export)
        }

        Settings {
            SettingsView()
                .environment(tools)
                .environment(settings)
                .environment(editingSettings)
                .environment(updater)
        }
    }
}


/// Quitting waits for a running download, ingest or export to stop its tools and remove partial files.
@MainActor
private final class DownloadTerminationDelegate: NSObject, NSApplicationDelegate {
    weak var downloads: DownloadModel?
    weak var editor: EditorModel?
    weak var export: ExportModel?
    private var isWaiting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isWaiting { return .terminateLater }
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
